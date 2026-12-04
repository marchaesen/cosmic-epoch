#!/usr/bin/env bash
default_target=cosmic-epoch
root_url=git@github.com:marchaesen/cosmic-epoch.git
untracked=0
self=restore.sh
untracked_files () 
{ 
    if [[ $untracked == 1 ]]; then
        git ls-files -z --others --exclude-standard -- . "$@";
    else
        git ls-files -z --others --exclude-standard -- stashlist.sh;
    fi
}
snapshot_base () 
{ 
    local c;
    c=$(git rev-parse HEAD);
    if [[ $1 == . && -n $self ]]; then
        while [[ $(git rev-list --parents -n 1 "$c" | wc -w) == 2 ]] && git diff-tree -r --raw "$c^" "$c" | awk -F'\t' -v self="$self" '
        { split($1, m, " ")
          if ($2 == self) touched = 1
          else if (m[1] != ":160000" && m[2] != "160000") other = 1 }
        END { exit !(touched && !other) }'; do
            c=$(git rev-parse "$c^");
        done;
    fi;
    echo "$c"
}
repo_state () 
{ 
    ( cd "$1";
    local base ex=();
    [[ $2 == . && -n $self ]] && ex=(":(exclude)$self");
    base=$(snapshot_base "$2");
    echo "$base";
    git symbolic-ref -q --short HEAD || true;
    git ls-files -s | awk '$1 == "160000"';
    git diff --binary --full-index --no-color --no-ext-diff --ignore-submodules=all "$base" -- . "${ex[@]}";
    untracked_files "${ex[@]}" | while IFS= read -r -d '' f; do
        if [[ -f $f ]]; then
            sha1sum -- "$f";
        else
            printf '%s\n' "$f";
        fi;
    done ) | sha1sum | awk '{print $1}'
}
# Recreates a snapshot taken with make-restore.sh.
# Usage: ./restore.sh [--force] [target-dir]
#
# Without target-dir: run from inside a checkout of the snapshotted repo (or
# one of its submodules) to restore that checkout, like make-restore.sh;
# anywhere else outside a git repo, ./<repo-name> is created.
#
# Every local change of a snapshot ends up staged, in every repo.
#
# Without --force the target must not exist. With --force an existing checkout
# is reset to the snapshot: local commits on checked-out branches are moved
# away from (still in the reflog), and tracked changes are discarded in every
# repo. Untracked files are discarded too if the snapshot includes them
# (make-restore.sh --untracked), otherwise they are left in place. Ignored
# files (build output) are always kept. The top-level branch is never moved
# backwards: if its HEAD already contains the recorded commit, it is kept.
set -euo pipefail

force=0
if [[ ${1:-} == --force ]]; then
  force=1
  shift
fi
if [[ -n ${1:-} ]]; then
  target=$(realpath -m "$1")
elif top=$(git rev-parse --show-toplevel 2>/dev/null); then
  # Climb out of submodules to the outermost superproject.
  while super=$(git -C "$top" rev-parse --show-superproject-working-tree) && [[ -n $super ]]; do
    top=$super
  done
  if [[ -n $root_url && $(git -C "$top" remote get-url origin 2>/dev/null) == "$root_url" ]] ||
    [[ -z $root_url && $(basename "$top") == "$default_target" ]]; then
    target=$top
  else
    echo "error: $PWD is inside $top, which is not a checkout of this snapshot" >&2
    echo "       run from a checkout of it, outside any git repo, or pass a target dir" >&2
    exit 1
  fi
else
  target=$(realpath -m "$default_target")
fi
if [[ -e $target && $force != 1 ]]; then
  echo "error: $target already exists; rerun with --force to reset it to this snapshot" >&2
  echo "       (all local changes in it and its submodules will be discarded)" >&2
  exit 1
fi

payload=$(mktemp -d)
trap 'rm -rf "$payload"' EXIT
start=$(awk '/^__PAYLOAD_BELOW__$/ { print NR + 1; exit }' "$0")
tail -n +"$start" "$0" | tar -xz -C "$payload"
restored=0

# Paths a restore can change in an existing repo: its current local changes
# plus everything the snapshot writes back.
candidate_paths() {
  local dir=$1 b=$2
  {
    git -C "$dir" diff --name-only --ignore-submodules=all HEAD
    git -C "$dir" diff --name-only --cached --ignore-submodules=all
    (cd "$dir" && untracked_files) | tr '\0' '\n'
    tar -tzf "$b/untracked.tar.gz" | awk '!/\/$/'
    if [[ -s $b/changes.patch ]]; then
      git -C "$dir" apply --numstat "$b/changes.patch" | awk -F'\t' '{ print $3 }'
    fi
  } | sort -u
}

# One line per path (read from stdin): its index entry and working tree content.
path_states() {
  local dir=$1 p
  while IFS= read -r p; do
    printf '%s|%s|%s|%s\n' "$p" \
      "$(git --literal-pathspecs -C "$dir" ls-files -s -- "$p" | awk '{ print $1, $2 }')" \
      "$(git -C "$dir" hash-object --no-filters -- "$p" 2>/dev/null || echo -)" \
      "$([[ -x $dir/$p ]] && echo x || true)"
  done
}

# Apply a snapshot patch (extra git apply options after it), skipping it when
# it is already applied, e.g. committed together with this restore script.
apply_patch() {
  local dir=$1 patch=$2
  shift 2
  [[ -s $patch ]] || return 0
  if ! git -C "$dir" apply "$@" --check "$patch" 2>/dev/null &&
    git -C "$dir" apply "$@" -R --check "$patch" 2>/dev/null; then
    return 0
  fi
  git -C "$dir" apply "$@" --whitespace=nowarn "$patch"
}

# Stage the tracked working tree changes of a repo (dir, path in the snapshot),
# so all local changes end up staged. Submodule pointers are left alone, and so
# is the restore script itself when it lives in the repo.
stage_all() {
  local ex=()
  [[ $2 == . && -n $self ]] && ex=(":(exclude)$self")
  git -C "$1" diff --quiet --ignore-submodules=all -- . "${ex[@]}" && return 0
  git -C "$1" diff --binary --ignore-submodules=all -- . "${ex[@]}" |
    git -C "$1" apply --cached --whitespace=nowarn
}

ref_name() { # branch or short commit of a repo's HEAD
  git -C "$1" symbolic-ref -q --short HEAD || git -C "$1" rev-parse --short HEAD
}

# Pass 1: clone (or reset) every repo and check out its recorded HEAD
# (parents before children). Repos already in the snapshot state are skipped.
while IFS='|' read -r rel url head branch kind id <&3; do
  dir=$target/$rel
  b=$payload/$id
  if [[ -e $dir/.git && $(repo_state "$dir" "$rel") == "$(<"$b/state")" ]]; then
    touch "$b/skip"
    continue
  fi
  restored=1
  if [[ -e $dir/.git ]]; then
    if [[ $kind == full ]]; then
      git -C "$dir" fetch -q "$b/repo.bundle" HEAD
    elif ! git -C "$dir" cat-file -e "$head^{commit}" 2>/dev/null; then
      git -C "$dir" fetch -q origin
    fi
    candidate_paths "$dir" "$b" >"$b/paths"
    path_states "$dir" <"$b/paths" >"$b/before"
    ref_name "$dir" >"$b/ref-before"
    # Submodule worktrees are left alone here; each is reset in its own turn.
    # Plain -f (not -ff) never deletes nested repos such as submodules.
    # Submodules added after HEAD keep their worktree; drop git's rmdir warnings for them.
    git -C "$dir" reset -q --hard 2> >(awk '!/^warning: unable to rmdir/' >&2)
    if [[ $untracked == 1 ]]; then
      git -C "$dir" clean -q -fd
    fi
  else
    echo "cloning $rel" >&2
    mkdir -p "$(dirname "$dir")"
    if [[ $kind == full ]]; then
      git clone -q --no-checkout "$b/repo.bundle" "$dir"
      git -C "$dir" remote remove origin
    else
      git clone -q --no-checkout "$url" "$dir"
    fi
  fi
  if [[ $kind == local ]]; then
    git -C "$dir" fetch -q "$b/local.bundle" HEAD
  fi
  # Never move the top-level branch backwards: a restore script committed into
  # the repo can only record the parent of its own commit, so keep a HEAD on the
  # same branch that already contains the recorded commit.
  if [[ $rel == . && -n $branch ]] &&
    [[ $(git -C "$dir" symbolic-ref -q --short HEAD || true) == "$branch" ]] &&
    git -C "$dir" merge-base --is-ancestor "$head" HEAD 2>/dev/null; then
    head=$(git -C "$dir" rev-parse HEAD)
  fi
  if [[ -n $branch ]]; then
    git -C "$dir" checkout -q -B "$branch" "$head"
    git -C "$dir" branch -q --set-upstream-to="origin/$branch" 2>/dev/null || true
  else
    git -C "$dir" checkout -q --detach "$head"
  fi
done 3<"$payload/manifest"

# Pass 2: replay index state, working tree changes and untracked files.
while IFS='|' read -r rel url head branch kind id <&3; do
  dir=$target/$rel
  b=$payload/$id
  if [[ -e $b/skip ]]; then
    stage_all "$dir" "$rel"
    continue
  fi
  apply_patch "$dir" "$b/changes.patch" --index
  stage_all "$dir" "$rel"
  tar -xzf "$b/untracked.tar.gz" -C "$dir"
  while IFS=$'\t' read -r sha path; do
    git -C "$dir" update-index --add --cacheinfo "160000,$sha,$path"
  done <"$b/gitlinks"

  # Log what actually changed: the checked-out ref, then each file whose index
  # entry or content differs from before (every snapshot file for a fresh clone).
  echo "==> $rel" >&2
  prefix=
  [[ $rel != . ]] && prefix=$rel/
  if [[ -e $b/before ]]; then
    ref=$(ref_name "$dir")
    if [[ $ref != "$(<"$b/ref-before")" ]]; then
      echo "    checked out $ref (was $(<"$b/ref-before"))" >&2
    fi
    path_states "$dir" <"$b/paths" >"$b/after"
    changed=$(awk -F'|' 'NR == FNR { before[$1] = $0; next } before[$1] != $0 { print $1 }' \
      "$b/before" "$b/after")
  else
    changed=$(candidate_paths "$dir" "$b")
  fi
  if [[ -n $changed ]]; then
    while IFS= read -r f; do printf '    %s%s\n' "$prefix" "$f" >&2; done <<<"$changed"
  fi
done 3<"$payload/manifest"

# Repo config is never cloned: register the textconv driver that .gitattributes
# uses so `git diff restore.sh` shows the unpacked payload. This runs before the
# submodule housekeeping below so a failure there can never skip it.
if [[ -x $target/textconv-payload.sh ]]; then
  git -C "$target" config diff.payload.textconv "$target/textconv-payload.sh"
fi
# Same for `git difftool`, which ignores textconv: a repo-local kdiff3 command
# that unpacks payload files before showing them.
if [[ -x $target/difftool-payload.sh ]]; then
  git -C "$target" config difftool.kdiff3.cmd \
    "\"$target/difftool-payload.sh\" \"\$LOCAL\" \"\$REMOTE\" \"\$MERGED\""
fi

# Register submodules and move their .git dirs under the superproject's .git/modules.
git -C "$target" submodule init -q
git -C "$target" submodule foreach -q --recursive 'git submodule init -q'
# Cosmetic: a failure here (e.g. a submodule that already has a non-empty dir
# under .git/modules) must not abort the restore, but must not be silent either.
if ! absorb_out=$(git -C "$target" submodule absorbgitdirs 2>&1); then
  echo "warning: git submodule absorbgitdirs failed; some submodules keep their own .git dir:" >&2
  printf '%s\n' "$absorb_out" | awk '{ print "    " $0 }' >&2
fi

if [[ $restored == 1 ]]; then
  echo "Restored into $target" >&2
else
  echo "$target already matches the snapshot, nothing restored" >&2
fi
exit 0
__PAYLOAD_BELOW__
‹      ì=]“ÛFrJİKŠUÉ?He,WiA/‰Å'AR^eéî¬:+r´Ê9U*‰,ÀøØÕv«ò§û+ÉÉ?Ès^Ó=3 äre‹›Ø©–ÄLwOO÷tOO@È'>yQ X–É>¡´?;¾Ãx@ÌOÏÚƒE–Û)!ûèêÿb‘OÅÓÇšªû®oéšn©6rÍiª¯ºtôÓ'Èõ¯jºfô¿²ƒşİ…Íi&'vî.>¦TêhdlÒ¿®©FKÿ†eåçlWù•ëß|Ÿ‡ó 'ö‰GÀNÜ8[îpRšÓTÎhz¸”8ÛÛ{AäÑ÷ddM|ßÖeÙë¾1Òˆ
Ê7ŒŞp8¼­‡Şñññ­½|õªÖ`Dá¯Iàò5EægÔ=U{ä¿,ƒüë"ÍòS³^õ"Rvxª+=Ò~N^Ú‘=§q®tëÆ‘µo_D@1ßÁ÷§a`g§^%¡}5\2ğÃ+Ğãí9ÿL:?Q¤å×RzŠ:q4¤gê¶>Ò›Ò«€¹ ªK”‰®¢Là¯ª P˜H†^–“é)qìŒ½ %'äÈ	¢#øŒì%%ÇähÈ zÄsŠl˜¥.ÂáB=ıî»ÏLFÑ”PT³…RÄ`¨C•}Í®²œ.e¯“RïXˆ¦$NE!z5"G½cš»%¨ídqXät.i!¹!µ#)ãĞû}DX†Ì&È‰½¼32àÈˆÛ#Ÿ“çÔ·‹0')uƒ„’ËEà.HZDùµ@œ"½aJZF 9qøi³Fª²&¨ª±.Tğ)4äó~Ú++¦­–Á"êÈğùgùğ$T€,™önnê0â››Mhù2ÁÉ³B«*8ÚqZ§m=›.ã¨rÀÁJµ77Û¡ïĞÏl§Ü‚ÍãeôÄäZ§…íwa&ÓmL ˜Lÿ	ZYI<}eÛ´é2R˜eÃ<CXƒˆ³ítÕ
G¢:í{¦,Ûš§[&m:’.<îSºZ˜ËèàqáÏW_õÈÛ
 \$†É)y¨Êóaï¸VóE^=ìÜ—IÑ(Ï şíC7’äêá€<Äıeşğ]ï¾×Â_cÙ!şƒ	ÑyöÑ}ÜÿuÄÿ†2Òñß>Êúåô§ôq«şMµ¥]ğƒş÷PFt4²uÕ1LW5mÏ÷¨gúlÊlUª71'šnyãƒsşe–ì¿ˆòÔvÏ©'ƒ¥Èó?ß¹ÛíßlÙ¿ièûßKùûûkşå7ÿıõ7ğùŸùŸWË¿µşRAü«õ›ÿ¯¿;z İ‡òiØ?˜üˆzŠãL&¾ª®IG®ªŒ\ª¨eY÷’ÿ5ÔÑ!ÿ»²ƒş?qşWÓsÔöÿÊH=øÿ}”Ÿ”d0&ºîè,›9òmÿ§'4L2h›dh&Kİ/µ/å4ƒ.kW‚y]5LÍ¦²<rF†>öšÌ×á9ÓõdvdbşcÌâ%…Cüˆ„öMgY‘ú¶K%{»Ë
Ù—Ë —ú{äs '''ä»”f,/b“,ˆæ!%nÆ)¹òEU7L‚÷0Z§ğ}š’|açğ‡’‹€^&qš“ÌµCš‘<fÕŒ™‘ç}¼¦y‘b¶Ò·ÃŒş@.4b,-“9ô·°3ÅıeE‚½HÆé»˜³Já#âä}LŒ9$"vD²ÅR B2œîŒÑ•xJ±9%–EN±DÙ×óo±nÀÛ,hAg h/¤ öxù»ú²"@ß¦2çİ”¼õuí1ÑßAKŸŸæù z¤99‹—Tùù>Ì.¬:{3Îû¬LâÛÙ,¥¾Ô'„W’Â’2±&ÔÇ¼úæq«'é2ğòÅ€,(NÓ~½Ç?Ó])®h®æıõ… î5‘Ø…ì†ö2‘YUVúäRèÚtúòé?Ğ.@öñêj\
Ÿ’r¸nJaÇ?¨Y:wl!iÅ¤àAJûƒõÊyW¥S¯,YªUÕ5]«–J´~C+ƒZ	SX\_¬fs½„a•£ É pà¨ŸÚ ±3ëãºè@´óÜvSø#ŞSŸu¤”ÀœÍÒ^åŒæ3fyÙyG|’ n]+çŠ¸ìènåF„TÀß€]–R9§4ÉÀ
ãK˜ÕÌb9OG|”soãç up•AF“4¾‚-''lWT7ûyÍÏ2ÕM+öÁK%)½â"#—à
;&6ˆkÎİX 2ÓÊäº8ş)ùkÕE´w|ƒç.èZƒËÍXgª‘Äô¦*C8ÿsaÅÒù¾‡éª©ŠªÌx‹Ä?„‡y[Œß8¨y~ÙàA^àe,O×8Êròõ‹7³—OÏş8Å™
ìI*ùòKè¼	Q¯¯2K\ÄªUF\‰UÆÓ<ÃSa•QÆ†i8&®2–iÖV™~µÊ”5¸Êê@UÉ1~°ÃÎ"£âc–¤qÃR‘M§Í2˜E³0vÏgÜ«N/ÔéÔĞ5|rŒu°YQ¤W)NŸáÔxŸ?æu¾íAİ‡ßÃÇ€,‹0 jÍÀõ'7*sós¤_®"€ñ¬ºà¾PVUg˜LD¶B¦iŠxcÇ‡æ9«‡A~—ÆLÉ¯ã"ò8tƒ‰¸È“ûáûRuÎ/_D~\~/™¨!§”¾GÃ„~pq‹ãä–æÙ¥}B³,.R$õ=¿>c—‘…BªA¥t€‘]Í¸Ó	¢ oŒ¾·ÔûtzY®TĞ{ø5ûv[ÇäJbıù>äâ¹¹°Öc÷g‹åúÎ
§>k€@½â®¤„ãtÄÕ‰´:sÄb;e`•6·F¤f}—Étj‡ÉÂ-cpAÛú>là£E×˜Áhn[’Y®Sf°ªuµC}lTj‹‹8¨Éô°%V‚Î6‰½ÕQ¹"ıj@¼¬gcYµÍ•› ”náµ¨bÆ= Ë&r¶ a¸2ØºâÇs·ck eTT
· –ÆÊˆ*ëğ^íÇÓºâ­¸ğAu‚zúò,Œóï ¢ŒeÑ¢ØÓ7õph‹Ì§«€IP¼UG0úäŒA|‡ Üwğ›aÒ?©O—¥†¾¸í™²8Z4`èZ±/²ÀŸ~‰·6“KP B˜jëó”°Êv`Óó÷%?2ğb{ØçØ<XÀÕğĞ”‡,öˆ vaaàòù[¦Á•S§€½À3$İ×;
¬$*1oÅƒš`™„¤ceù’Á@”ø„ø°7ªpËX¢¡gÜ“KĞ…²íÆkšÁbYâ×Vµ'õ8ÿÕ¹„²R•"Ø¡Os00
B£bIØäû#„ådû+&2„Ì8“5KA¦ÇÜ‰ÃWHŒG¶ÁœñU_ğ+õŸ”4±´ü–ì@ßÒ£¸¿OÁá çr|z…ÛtíwBİäÛv¢R	w›­Üm$ëÓGÑÖQ!Ìò÷\Qºb°;·4}0ŞàrJÅ´•²²öf‹0ğ§XùRÔ­¬º¥A¤µ o2åÕøWoYßWÍgØZ÷2÷æÙ¶(v¥(Ñåæà¹Ş+×Õú`˜M®uüãbJ6ä1X¸o¡¹“Iysú§ö<(KµT6«k‹Rb§°°ÊUMémZÅJàÔêVXÃ:_ÄÊÕk:èåj[°ôÆµ­lYcó–2xû»¹`Í€±ÀòğŒy{oåå§íî]aqŠØ.8P*7ép.q‹Ùê ¹ÌJM–d¾IıÊ?·±·ùNkKF©[Íõ7Â- ¾îv¦•ZëK0ÃbßÅ
aZ::sbqÇ³uªµémåœe¯ZÿOÔ n—¼Á …„l#¾Œ2!ñå£H±Éd1B]tµ3¹eN„ÏE0Îªê¬-mLrI— \Ìâ³Á¼H©6Ã)ğ¸)„£äVqºêQ®7€ƒ6¬K–'kôø«Œå%woı:&4™eA".r©/DÈ|ÚØ41¶Ş]†í"ØâyÓÓÒ
PHíÁÔ¡ë3°Ğ¨ã½ßmøº p®²ÑÏVi*L³1Õ£¸rCÕ¸İ<ı*etÑÄÂBä®„<ËÖ/–Ì´dò*¢èİ¶ÏÜH˜Æ´ÚjrŠƒ>Ìá#[ù‚'!÷bšÉİ„ê2Z¥òÚP7<Ñ}!wuV€xZº\\!:CK)N
é²±ğ4Öœ±àı-0V‘ŠúLú-Ğ‡¾à¹ NŸõõ°k²•“«AT”›I‹İ“?Q4î`=Ò9fÖ£8N>“Ê¹>%ëœÈFtr"Ìÿ“Úïİ…bgHˆcÙF£¾Gÿ>ùSuµ+^÷[Ûp~JX·•v0â”’2CvïÍn%+XøY"Iìh=½røU"º^%²Ñ¶71Ó–eÃ÷LÏ˜¬Ÿy6V)éF5;ª³GpÆ«YŠñÙ4£?N§gaàÒ×poÎ	ò,êtšKœ]ŞÀ'pO™p/×r>ëØ"s)’=ì(åM|N£Í˜"ÓT‹Á‰1–ÍÌ ¤ÅQğÀVj:	Q	r9÷´øò<Àj&‰2PÑôÕ¦UKŞ÷•§­ù"æ¤°hÎ€³ôJzÄªf°4h¿ŠGÊ~ÒÃ×™¸åÂè ù‘N3PÎûó·Ë"ËgÀù;^Ñ<›åAÂ*•!6@åj#±Ä»Axã)îD&¼½–1g&’äÏXì/˜õ*¥s§Ç¢O8(^¶‚¼6¶BÇ›*_Â%ôù[œ—° æU£U]ÍÂ ¢&PjãÅ`@ª±ÆÚÀ‚)|&
ÖöpÎ–×ı>!6Œ|Æ×o,çÕ¦¸~¸ôd}UìØê¡ªˆÕ·ÃHƒ’óğ«lÉ~Â…tÍZ®Ézüƒm>k‹q×R,¨×"¦Õb×hÓ®G³¬—¶k]õØn);m÷Yë´Q}ÃW\U&à–Ts «Ûíîv‚dm?ú´¹ù¬‚0v¦8 àM!Y¿ûàG¥×ô½3Aé‚K«a»ªFf^bb+7ÒÍk$Ş¤Ö]vÇõ»ºeÔhªl¯"Šgó,p*>¿XÛ8’¢jÊãuD‘(8-¿lA]ìjÚBL±M]×¨¹Óú¨Œ…ˆæËÁú«óÒŒ4·W6èÆ\…³O6Çrk˜*²ãe˜º‘Ğ}–å¦#~_×üÚtWG²óôzÜ_ é–ÇíØ}–7ëtmLùÜ˜w½äk0Ü¹ÌôÜ}VÎÙk^Ï§oI–_àC;ÜÿyÏ©¦~¸ÿseıßÇó_†iô¿âXº£(Ã+š	Ê×¨§YÇÙÚØ†fX†bhê/ĞõÊƒìÿ>ÿ2µƒıï¥ÿúu°Ç»–eS‹Zškèt¢¸ß=Íµ4er?ÏéÊáù¯}”ôÿ©ÿË™ÚÚó_–rğÿû(ƒñc5v’À~*/²¡R~4°ú—€àçwÄÇ–ªÚšé˜²<QlÃt¼Öï\İ•*?§¸+ÿÕ,k êø»YV=SÏIM§OVà²c–…ëmçˆ2Ş/h$]Ş”§®y¶vI£"“ç4g¹G×——v"]/¯‰´¸îwd,*Â)Çƒ@éÙ²ˆ'ŠØ.nsJˆ=ZÆÍfÈ*&'ÙÁ„ã?ŸÕZ¤m‰%¤’ÛÙy‰¾yDlTEâ´
W&ë:}™Í§ÓgÈ;êrÜN%ğv bÚb$gùû*™tâÕaaª^Æ”\/³ùu5½xz>“Db£:cã|‰b–€[Ğ0/¶ISb5µ=zÄ'À?W¤È?ÂÛ–[´jy¼¤Hfˆ$Î&Xì Î·Ü®P/åôŞ¼­s¦Bhñ½éV‚vóûL»éÔÁ5Jz‹spP>Õ4c¬¯Fôî6n:òŸ;4	>°ëwÜtWsÎyÒzâ¦÷q.ºf2wtÕMÌòäXsÇõmY¶F¾æ]ã#]v‹ú]w›ùà³Q9fŸ«{´Ø}ÿ›œõÍÆó¥²àäÛ€ûxİ×Şl<$Ã‚G¶¯¿šâé …Ìÿ¶KÑkUK½étóü¨¡¬î[[¿ °¥üI=yx;óçÏÈ‰Cjã™1…Uˆÿ¬a¶ˆ‹Ğãn…á2i7Î‹×W…Õ¡qıq[,ìÌ…fŸñ;û8&½ mÄ-\³?xê×îoœÖâoUÖ:xVİ8AGº8 ™V'æ?Ç£ívõlûä¾nÿ4ñßñÿ½äÿG‡üÏ^Êú¿—üÿÈ:èÅ 7rœñÈÛ¦î«cÇ3EÓ]ÇÑÕ‰¢Lgb+Èÿÿ2Ëö/ùı`ÿ{)‡üÿ¯»È'ªîit4R½‰®ÎÄÑmê¨–k*êÈ¶mÓ¼Ÿü¿¢òÿû(;èÿSçÿUİjëßTôÃı?{)»¾—Â§>UtYÖÏ‡»¿—‚ÿ üeÙõÏÙû%’8†v¹šõHó ÊX“k‡.fîÎó8a7Ä4ã?# êŒı€I
Ì¹¤Ô(’¹iäÉiº";$—Ô)Ÿ· J!½ !¾u‚ˆW=°¾ğÅ)õƒ÷ìê¤È¸g
C€é1§ùPà¾ 8 õˆ| Gà„UU© ª^¼ûáˆåf†ÕK38­’¤†Äht!}óêåïØ«(ä0yÔˆ–ğĞ†Übªäg£(DlV/ãè¦ÙñæŠ^½¨ğaoIÅ¬eLÄŒÓß´=E–<²¨²-ıÒ™yáIrŒ÷÷0§èàé”ÃvF”üÿ½äôÃûŸöRvĞÿ½äŒÃùÿ^ŠAÕÉÄµ[ñÇ0Fmººªë†ïXš«h¾ïÔWƒÃüe–ìÿ^ò?êÁş÷RùŸ_w‘O4eä›êØ5uobZXŞÈ÷ßôTs¤P×¸—ü¦Şÿ»—²ƒş?uş§+şi‡üÏ^Êú¿‡ıŸn‡÷?ì¥ì ÿûØÿiÆÁş÷RÔ	«†îöÈ5¨cê£Dÿ°˜Xc×õmßö¿Ğ²ƒıßÇşOWö¿—rØÿıºØ¿á¨ª>q'JOõmÏ³l×um‡úÅUïcÿ§+Æáü/eıêıŸ®˜ÖÚû?­Ãı_{)Í‡KìtËx|ÏdTâDÖw”	ÅWÙP×ô5×j= ²Ït¬*øíïÆ„½A~Ân€g­ÃæÙ:;ª~öôõ^ÍŞÀßß½™=ñúhP¤õñdúsö2¼I½XˆÆ'iÌn8¾â¡ë½ë§BoÈ[¿ ôLü®7ë—·’°áæ¦ƒ¬8´ßH¸lÿ_ö®­·‘#;?W$6F—º_ä!k;ÄvİÇërJb†ì&º›Òhıï9EŠ‰’í¶FìN¤ú^$vw:un]§º.ÒÓ/îW÷Ï''»oşùöSl»é5T±nò¾M®ñn>TÅî»:6¿OàcîuÛ*·Œ`¥©©ÿ*³N)oz÷°ö+Ök×›GµëÍÊğ©|ÔkªYuÙŞc!¬,¸ÍîzXr|’Àu«Ú ñúôäoÓí|Kˆ®êfaÃÁŸWU^n²¡¼Âşåûï¦hÛ|®²¶pİšÃo¿şfš9»Ülè¸ÏÖÉÿ´u…2ßPÂ†ß‘8Ùø×|{k+†õ²»¯îiİ5İ,¡4…Xí5¯lhüÛ¼Í;À®	nîfáíô!/®*ÌàM4í¶;ßRËhÓ“&m	mˆÜıÉıë»é&;‘­à¸½e¨İúà04ûU³ÌKpîÕÚ`‘ÇjËWZ{&ıÓæf¦öÓ=ù÷4Ö—ùë†ûtï‹aºe2¿½GuÓÄ;ŠüClsægÕ:}3rµ¹±È»iNO–wòÙ´(òöÑ2Ÿ’€?ĞyJ˜Ö¾Ù¸Iû›jzèVén	fdİ,?¦{ªú¼FÜ8Ï‚:=u,r-áó—ñuxıÍåE§äM?­³Ãë?mÜøèxz”ëL‹îèÇ2
ğÚĞ£ÿ7Æü©ËüŸAĞCÿ#Œÿ
†EÿC@mRH)Oõ‰)2åF¡PfIîçSÏ(÷%ò¿NôğÿÆ•ÅÿAÿ}Û@ÿwš{F<t0N;*B"Ée¨iÿ7VÆ‡@ı0ÿGæ.a‰ÿ ‡şÇÙÿ£Œÿ‚úeı‡.ş?TâTˆZ'¡˜…$•
Œhø¿ÒÌ…’ÿ½NôğÿQÖ”ùŸÃ äoèÿ@¥Ò‚ê<%Êz‘„#\22ÖãäyşGÉÿú#ÿ£´|ÿ=ô?FşÇ¸(ú=ô?Fş'ËşÃ€ "¸ŒE&±2ñh¨LÅRglT¼ìÿøJÑÃÿÇÈÿ)ş?Jş÷¶qzÆ}ÈlMA¦.Å„÷TÊ8Õn”üO³òıoôĞÿù/ãÃ ‡şÇÈÿ„,ßÿAı‘ÿiUü Ò¦HÀÆ#§!zIM’	f$‹I0™ç%ÿ{èáÿcÌÿ$¼øÿ (ùßÛú)éHtÆ*
´"Š±qöÿWºœÿ;zè”ü”şÿ è¡ÿQò?VÎ=ô?JşÇŠÿ‚$"ÓQ`‘9áM°&„à%a³`©2«’ÿ½Nôğÿ1¾ÿé²ÿÏ0(ùßÛú4„€Ğ–	n”šjÃ½´ÉNµ†Qò?BKş7zèÿàù§ûñ_”ó_ÂK’¾;#ıu‘şªÑÃÿÇØÿ]Š’ÿ‚ú#ÿ'¢ôÿuŞDÉeJ1º)n˜ÒÓ©ÑejJşÿZÑÃÿÇÈÿ)-ş?Jşÿ¶qz&“6ª<£‘%o¥7%‰³ş“©’ÿúeÿŸÒÿ=ô?Îş?åü—AĞCÿ£ìÿ£ŠÿÊ4µ,o¸¬ÖD`„ˆh…Ãt$^2,/ûÿ¼RôğÿQöÿáÅÿAÉÿŞ6ĞÿµçmbFY«˜ò’Xa¸tšKHÔsşsöÿ’ÿ=ô?ÊùÏ²ìÿ2zè”óŸ5+ú=ô?ÊùÏºøÿ L2ğ:È 4éTPŒ(†y ã&ÒH‰ÜXYò¿×‰ş?ÊùÏ¢øÿ (ùßÛú¿c.”g)Ã„õy H “ãœÿÁsÿ¿ä‡Gı8ÿ£šŠışŸ$´¬ÿçÿB[¯š íY„äVóî¢W°pg¡^œ¶·m­N¿ªÛÅ,äãŒÏ®é™ø|;ó³ù¬»½ø{]/òß!4©àfš_.ê¸; u3õxk,§§T
/-“ëYÇXßõYµšïf¿#yr29&Ó÷4OM~ÿE¶™î¢®.æõå¬:OnŞÂq{Uß\Ô×ĞÌİíy×¬àxV…Puç’_Ïàæ""ÜUWİ¬ZÕ«v~{•ósÀ;«Öµ] ¡¦«®]SùròßÓïê)Ê"ê<uİª8­ÓZ2“Ğ_7»^-|±¬ç³pûl©íÑé§=”IÄÔŞ>{Êû÷:¬Úd
W³ªûœVl(ô“câÌICÄËÊñƒ=	f«<° —Kp«\´Ğå³®Ûç6ã1¥a%$L‚ã
ô	NöãJ>rù"Ík—o_Ü OõÍ&
¯ouÈu|x½½røcïÎ: :p¬º:×ú\qÜï§Â@8ó’ab[ı
Ö’Fp®Üõ¬n>³	;:=;_æ^\”ŸøØ“éÌkïæ‡jX5mİ\¤z>GÀ¿äŸÙ§Hd¥O²2¼ÅŞ±q5‹€fõê¹ïµ'(õ­p‰ÎØK‹ö'{’ı®®†,ÆğÈE}‘°ÙŸ×¤Fê:<ÉÊà}ˆmp•>Ş¸Û¹{¶\÷Éô4W-<h^L¦ØØMî°ÕÕ¡ã,ÄKì¿Tû"WXşª?W°OPê'ÛÀ˜&†¿œ½>ÅÉxÉa¥ºì»0¿ñŸg6æ)R#½½deø·×Sl\DÀ,ıÛµ!ØOĞÆq’6ôC{âfòÀ–<«–«îâîùg6çÃB%Å¹1‘>äá‰ñŸÎ¿YÜÄçY[N®gXî3[³¦ÑO¢˜Š	àÅ%ºáaO¢?ÿc!võ*\-]\Ò5Øóû¬¦<¢Ö³kà)Ñığeû˜›=7<|öÜúÚ5ñ"ÔUš]>³A{TúƒŒB½\Øçb?T«Å¼.6±àOuİ}ŸÒcÁrVUy˜§n>´K÷üxğˆNÏ‚âÚór/®Ç|ìIù‡+ĞÏ–äï¡çÉ¤h^nôå—e÷ÅîÖEæèüûU‡âOõªŠÇŸna'Sßó¿BÓÍ0Ã8Ş¤ùÛFw‹ê¹<ßÄ{%n·tM&3Ä÷‰üçE“OúiˆÉ/7Òp}5«9´çGGÇ™¡yşçNøßµkf®Zÿ[/³NÚóµ"X‚ë6İ»sEÈöB“Ã“‡VÇ]şyîÚØÔËl$Ï•Ì“ÄzfÔ¢^0Şÿ3û*Û¾¶~±¬gUÍïrÿ{-qã<Êc_—E®%ØÏßm‰çİ–øoî¶tJ~a¿¥)Šs‰B¨º¯ÿp”¿Q,o§G¹Î´è~,óÿo£ÇüQÖÿ–ùÃ ‡şGYÿKËúïA`LìñÆ]t4ù`ÇDŠÛ ™£ÂPbKèáÿcÌÿeÿ‡aPæ¿mdÿ<èµ×$qN¼A‹d%Ú+ £Ìÿ–ùü—2ÿûğè¡ÿ1ö¢¬œÿ=zèŒü•õ_Ã ‡şÇÈÿ°Xô?<S`õ’ªÄ¸H Xr,÷Ô3FsI)ùßëDÿ#ÿS´øÿ (ùßÛÆé™$Ò$ê’áÆ(Î“"6¸èµtZÆ`ã8ûÿŠ²ÿï è¡ÿQöÿ-ûƒú?tşÇµxtş+ùÿ0i¡XÖ„Ä‚QÁÊ¼âJ¨à­´ŒEŞˆ³ùÜMˆ¦Üåå£3Æ¤çšĞ ­%Æ+B­çïòd€õL‰“…«Ü%4“Aø¨´I&Dò¾CBš@VÑ&ç!b]ë‰'n¹<™Ï|ãšÛ‰BZ—‚ŠL2‚…ƒcDYŸwŠùÀJk’“ÊÜ+;‡®H¸"q£1Ÿ‰;QËÜ
t”Çš$¾-ç/'ÉmŒš3/¢Öæ¼ˆ8n©PZDÄ¶H1I”RˆO‘‰h8ç^Q¥áŠ§`…¶ØD$·…PšİS.a“ÕuòÂrêò¬<:IcP4Pj¶«)Ï"i'ÌjË¢)\Û±ÆL€À•GzFF>‰ñ²èPüèäÌ0Gc"M„#ÃÂ¨h%}”^
~[nêª(î¨"Ò“¨	Ó˜+‚aH_1(Í)Q>¢v¥â&¨DË,É¦	øgÁiPœX†‡–Cw,ÎªY7só“ºÕr¢³…X!# d¸0h¢I¨ J ü!ø¼;•µÜmKÏİª
WØBA9aÎaÎ
1*»¶+ š‡ä‹¬dÚ o.j¬·n&›m½sÈ˜Pu‰yT%Çv‘¨Dò ¬2r[®ª»Yš…õ*óvb|4h•ÒÊ$OBğ€É4ÁŠy4…Æ»ë6N¤1N2&–š£ˆ\		ĞfĞQ<hƒş©Ì‡	—2DÌÔ™TJ´|‹®gXl¦mø8pŸÄÎÄ–®‚ùÄ{F@šš¢eQĞKè€œB@ƒa“¿wË¹»EQ¢b¬“˜r&4q•F×üÈtD™qØk\›		¼Ôh“BÒ”J#-úO¤JòÜ:™¥~§€6 mVíUİM¸×LR}< ©3h“|À–4'øŠ²Bíølóu5ØŒŞ[Gñme1b)­SÒPÀÄ)Uø$•İÚë P ú”Ö¿†„&mEÌ¦´bŠ[¥İ~Á“è gâ“äãòE‚çÀpüÏš ‘w17Ÿ*Î3&Oº+XÀ=Â¡`Üq¨	­„£> õhŠ¡Jzg |Ø•E+…	F8-ZeÆ‡0Ä0´“OË¥õ¯·ÅÎ«Ğé[ÄQghÁníôZôÙl¡áLÂJ½+”\‡'tT—O¤ÆÈ©°Q_Ö”¤&IÀ`­ò€‘ÜÕ˜÷¸@ãñÊàë!if¤Fàµ!°$•RÀpÊ‘Lò·ÅnÜ|¾tKhÚ‰ÃxnÚšFrÉ¶V`œ1$Z‚Q7G…:ßİM=e®&J`/F£yá³ãÆR	±Ä‡œ|}¼Ã7Ë†Æ$Ï6RT{&Š¯…Ü,Í9sí oÆ$7h·ìİ²^~
6Öq.4ã	_èE–££uplî¿ˆd¨Æ÷~·ox²¬³p81‰0ğuDjhd!ĞIº*I$Q™Œ~×İ€û€á… |çbÃŠ„B$‚» Æ:ã(Æµ$ó›ïc¼<‰Ğ~èËeİtOïø+ïÿı¿QÆIéÿ)°‡-	í/1ìUPCĞÛ±‹–0ÂaËó2şûJÑÃÿGÙÿ_ÿeü÷mıŸkÌv¨ç‚b§“Å=Õ)ç˜ ÑqÆ1.ã¿C ‡şşû£ıf_%şg®Iúí%Z»uJO/Ğú…5I›•V›5Iïï¯IzrıÑû²şèsÑÃÿÇ˜ÿE4)ş?zèŒüŸ—ó?†sÚH’4#4qj×>)‡¤… &Z­L¤¦ÄÑ×‰ş?ÊúQü”üÿmı_@2£
†2cò's¡†[FÉÿ×óJşxôĞÿçÿIRÖ‚úãü?ÅÊûôĞÿùeÅÿI1A«$™RòÄ	©é‰’·€¾ä¯=üŒü–ó?‡AÉÿŞ6NÏ”õ¨2 šŒı”˜<©ÒÒ8:NşÇDÉÿAırş»*ñôĞÿ(ßÿHÉÿAıòı¯Œÿc=0BRà’Gæp«‰"@CŞĞinà^şêò‚ÿ¿èáÿ£œÿ.‹ÿ‚’ÿ½m ÿGÊW‘;b´)»£
Ò›ÒÊFÉÿTîÿ•üïğè¡ÿCŸÿÎ×ûñŸñ²ş<˜ÿëVqVŸ´Ğ\CsÖ6áÌç÷~O›|<Ê¯Ü½›úë3ñÓS›\^Óúğ„‚_+¿™ükO¬O, ÆS6}¿ùÇNñâl±œOÿ+Ÿ1ıy2L3\{[…iª¦ä×/*¼ıÅ?-Vİ´…y:Îâùô;¼ömü2Ú"wsò‰'çüêò_ a\Bw>=ÚğuÇL^œOÅÜÕ¾ü—Éû-³³éß® švW0İ„–Y˜ÎÚíóÇùXxhğ)×Mg];ıöëüÀbÖ¶ùD¶ŞÜA"(ÿôõ†â_0%ÿél÷k}ÜÅOS¸†ªÛÔs‹Y×AœŞd^Ü†ƒ›Ywµæ«u‹‡t+¼€¥6§Tÿ/{O»İ¶­äïä)xİ{z¥D¢	üR÷$NÚfÓ´¹uÚîÙT$@›5Eê’T§É9ûû„û$; (‰”%™I²cNKĞ` Ì0ü˜)´4ç½ØŸØ€é§:|},X™e@DòÒ
 ñ	ÏóLä'êºÏ7™ Š%wÅsöKœ3mÆJˆ7J¢ÑŒ€WjÒëHD`CH
6j¥Ùº£\ùE¶H¨ócùE\0M¼©©…I,'/]ËG–ëÒ×Â#¡zU÷dp.ôF»wO;Éfl7•¥¡0qeûôå§´z{\“ä5N^°ƒ+NƒæIh¼ØHMÇv –Óˆ¿fø¼4Oô[%ÀÍU
µéõi\»Ò%òîµ.ı@%×„•rió¬º ¶âí4¦…—,u@ˆyR‡Á›Ï«ŸŞhÕÎÉá‰LË!ÈÄ˜»¤+¨6™Æ*Ä¸àŠØr"‚>oĞ©ƒj´¡&À
sZ¤¼àÒTTtf4¨³r—ºˆõ.‰}q{¼*lRÎgÊAÎ‹}£½>×Ÿfd>x“ãtNV.d0ÜÄÚº¬†£»O)÷³ÿÛO’¬ÜZÀ¢Ü…°`áQafÜİ‰	T×06¿†‹<ç¡ò6Ê+‡2Ç Şëk¼ô@i.g!8Cî>Å8î/±Qå:†Z”g³İ€qJĞ3;Mã×Ğ•=@9å/¼¬ûÕõ“¯fØĞŞÒà5¨Öu>`-OÑ».„‡+½\ÙÊ!,à„•Í	S[ºúàRlS+Şs÷)mÁ6+[pŒw³iÊÉN¥•=¬{(‹èÆ"¤‚}L›¸*Ów±ŠÕIr1‡SFEN:s^.Û•#~šòë3ş‘O±qÒ^&ÛóÏœÄa—Ó–'í=¿V'íGˆâH×©Ašï6OÚûúË“ö>nÓp¼v´»ğ¯»²fyæ]Û—_½`	ÍÙ¹Ø&«ıû
^\LE¥´”ğ—øD¹´-X0__=4~&Y6ç§õ`kB`pZMËür¤½$€>ägH!j—ß<İÌx\«‰.Ëİİpøò‘áüëß„åÌ…ÖJuÙ<ólhY³éîf#@6Ï’…ˆàdU™|&Ï+.TV”Eú#úhY¤qyÂ‹ÓIb+Ñœÿ°$(¼‚lÁ½Á@–¸Ó¯’:k·õåŒ´{GWE%¤¡Ï!º`“É—A–%GàĞ³óÁpt•rÓÑc*ˆÉoR¿št–¹LüÎÂrIF~“d„œvÒúj5ˆPc’Ô)Ê–T\§*Ìñ„‚¹æÈD;5¬qÀhL¦aB
ş¾kíÛW`*Çû#¹¯¯ëØ'O˜&ÉÏkz²’7äBFˆ„ŸUN“ÈsCÊÿÒ*Gç‚´(Aİ¸
Šà’ÁÚAÿÅ‰ç°Ò¦µ×lˆ¿À€2*‹‹QS—*\QˆedXßN@¡5‰axÚgÙ+ ™‰Ë†¡ìÚhŠ•²òıfC}7¶˜¥?’v>ì|ıbÑeÏkvsÒïÔeúÇUÓzÊ>æ¿N&<äç:'•‘Äj‚oîiµŒ®¡$Z£%·É÷£ö,!—ÒÆ4n…äÇ¶İKÖöß»M•Ÿ¯hK~±âoƒËF['2ÔARØûaŒeÛc~.Úpß<Id•Æ|Âh÷â˜ó§Ôï\½¯ªw*ø@‹ëÿ}<ÿcY®ºşß´Ïÿ8XÕíŸQÛpmƒĞĞ³Bß"“—51}õ50mUÿó…ößÇó?®ªÿÜ¨çn6è‡®B;r‘å;V›@äbbZàla8ıäÿSÏÿt-äßÇû®©ü'ĞBş½¼ÿ¡â¿n …ü{yÿCÅİ %¼„‹ÏH@‰Ã,G
2Û
D]ß";²<„\ÿ}šĞÂş{Éÿ¦â¿n@Å7ÀşCj›>r0v]—Rì “ºi‘EÁ¬~Şÿ7\ÿu-äßËûÿªşc7ĞBş}äs±zÿ³h!ÿ>â?+ûï0!–Alä"3¹>	lBD,.¦¼Ü``Z*şû4¡…ı÷òş?Röß	¨øïfƒ~¦nS›–C#ÏÃNàºŒ0ÛqBË0{‰ÿ°…Uü×´ÿÇ¯ÿåX›şßpÔıŸN@=Ó|³¡…ı÷qÿâeÿ]@ù÷ÿc×Ròïp€pÄ(c>v£ĞÆAd˜ãĞ`‘…"@ìaå5?Mhaÿ½ÔÿÆÊş;ÿßl ûwˆC0
B×‘m:Ì1ÏŠ
LJ£~ò¿;–ºÿÛ	´÷mÓV×;òïåıOUÿ¥h!ÿ^Şÿt•ıwéya¸M\3'²|:!!	ïÒRÇqmCÅŸ&´°ÿ^ŞÿTÏt*ş»Ù öOBcÓ21ßq<ß‹ÀúÁ*¹ÕÚnOõŸÕıßN …ü?vşwŒ¬«õŸ‘:ÿwû¿<‘öaC´w:f¯B6çÉ¯
=ÏR-Øócu7˜m±çëºË"Ç²"Ü¼¼‡€¼-¼AŞ6ÅíaÓ—÷‡ok·µûé%OÕS­„8•iYš\ÊTa@P·Ç·n	„‰v ß9i·ï6 é–è[L€(`ß:xa–Sí'‘ ,œ»¼ùA\^œ²Tvzÿğ4|fór×DX±9YlÃIÉÈLşrëà"ó[ÙAÃ7¿=®ø †^w÷Ö`I¼8[”bÚj€ƒÙ¦µg9‹XÎÒ/xî¶uÇ‹8Eh=ìø,æ9e/ÇAœ6ˆ7zfù©~šf3¦“$\$ú]ÓåYœŠœ× …ÙL/J¾êOÉÆ<å¹æà)+
rÊ6û<j™Ç‹€=~ø¨Ññ·_»x±}ÿ.Çó<Iÿ]Šü·+ù]hx¾G‘÷Ñ«yƒƒÚjÿûßÿ£ı³Ô«>/„¢¬hß_”g—ÚCVœ—Ùüº5ŸåÀÊqš†,<ÈœQ<K“4crvNR&AŒ…roÉWz«LivQÔ§r,ó?[:™±×qªS
º1Û6«íİh–Ÿf:£t« µ^%›¹~,²Ğ~Í«<ŒI’nëÌMßôG&ÖîZö9Âø×¿YsvÍ aj	›‚‘üR/bÊ’ŒĞk:=ÉJÜiNfÛÄ$Òj/cvÁ¤pÇëO³×q’íçgß_3†L€8‘ôuÃD³ˆ­|ĞÆ 'YBÈV«ª#IR×uıÎWàYNß|—Æéğj§çÀ«÷Yöe0Í¬şÏEk_g9ø%í8.E6ÅM&œş^\Ã&áKÆØK‹³¬¼=Åvk¨O÷wV9øB<‰d¯Zã_°€{Â&cá ‘Íâ×Lû…'ÕÏßÅ!L™i÷y6j¹zhı…%`Œç']!o¬á<_¤)Û*ßÖ<ËEš\ƒ•óüiz©ÿÇ"«9ìÃ_ÚçXfu¾6lJ®Áye[ıI]ë²\{ƒoºv@®ÂD¬ãŞï¸«;¿®Ã HHxşFøşI?áÿ¯Æ·Jaë†M‘«øp)ğx¼4Jƒñb&]¯µcVäo¦ğÏ°©…¿~‰±É’ò=}gSJCêS]\ƒš¦;{ş®åÓwbœ"^4WÊ³_Ë¶®C ,Ï‹Ã6J™ş|ßÏËµãÈq,êèºåÚ®¤¹ö½$$ö¢pnØ<E³-3 /À†CÒx2©rÈg,I&“(ÅdR•D™üñ„]ŠÓÒ×¼ı¹hiÏ2‘Ò¸Öö¶J6+®­O&'üOÕ´ ƒŠpH”÷Ã¢œ/ÊG¯€Ğpù&É’ˆ¯'0[øğ¶J¹[­f2Y.g2yçå‚$ÓójZW[ø‡™Oe¾|˜ÃÛ/n‹åÂÖ\‘ËÕ‚©Ü&“j‚™˜ÖTnar›Æˆ³›µ¬é|ŠßÊéˆÔìb¥Ë<¼«×Qª%ŒN7¦2Ş¤õÜú\,íóÕ”â†¶Aó—'€q4Z÷Ÿhß1*†iˆ#mÿÒ|+µrV.òôj…€e~bàT.êİ“Ôù÷)ohÔ¥à˜2…97Œe]¨Ì—åG«ê®U7½*@°Zæ`õ	°¯·®Íµï±´-¨•Õ¹¡Á˜gzºî„±-ÇnauÛÈí±Àmè²Êˆ¬üV¹©¢B>•½•ª<x%(ş$LGZ(L÷GÃ@º»F’‚^¡Ê¯ÿÍmPvƒß–¦²ªÄx"Ê|ö+l\«ª]Cˆ×Š2_„¥0‰Ÿå*—Şâ!× jUáŠÊ:Yÿå"<şò‰hægèÇôè¨š0¯å"6qMöÒ’Œ_À×fhJl“"/Em0è¨‘¥ihËÑ–ıâ¢š¤+OSIm
Ô`W«O†'Ğ?âŒç,€Iób"U)’]cŒ–%L„†óz!K„ŠŒDMÍå?_Ümˆr%Óı<TîCºn2G"u£­µ‚uòôípâcy9Ø!5^,N
¸²Ù;Â²÷OH2P”^çf0l»½¯²Y/X9àh<Y:O’~¸ûóv† “Ğœ\jü”#D¯ıò\æ—üyU&Îµï=”[ GÀE‘…~vY@Ÿ5y0ÛŠé-é&»ÇG¯ø°t¯›¾rí_+§¸ƒİGÔ¸9Ş§à;o8¡7;ùÇëÅ—xí©£Õ‚ ¨X$t\ÎIQL!ø	¾|0Ñó]æ¬nv´eU£Ê9CëƒÉDºñÕJ…Î:Bg=c„ŒšÎV®|¯¼ÖÉH›/ñ ¶ß*U«‡|£«´,¦\»îiw(<Kÿµ]Œ_;’Ñ‰¬Š·ÃLwNb:›Û&LâZI¤¢øÎ¶¢|»¬<Ö½Õ<ô¥óªö¿aU†ƒ‚Ğ%öWIí³'±Ù8Ü,Î°Q¢…Ï(®f³díFq—ª–Ä£<À60¬Ï[š7¯Õgğ½±˜QE÷JmbSùÛà+ø±ã×zQ:ò—»ÄÅëíqtE!ß!ü§hàu“âVx©—1…†WçÄiŸ^©ÿ·Áà;û=æÚI6Å$Jˆı¥ªjÉ75.RYÈ$'Hğ}rW‘E">Ïª"¤~EmWõ@*Å€‘wéPIÎ÷(0Gi©¾[ôvÕ/c
|¬ºUêò†Ÿ³%{U¾Ù6ÕïBıV£ÏHq>Ó§L\¬äÅHÅ÷D\;†or#ÍØR5èíCYÏz«ù-îÿõ‘ÿÅQù_»òïãù?dª÷?:Ó61r=yÈû>¦ÛFèy 6XˆlBÔû_Ÿ(´°ÿ>ÿCêıÏn@=ÿw³A?ô#t	6½ˆYØC¶AG±¼ÀÃï÷òüâïÿ¨çÿ>>´ÿÇ~ÿË²íÍü/ØA¶òÿ]ÀÕçÿ8?Ê±,½|(¯Ş¶ÊıÂlÃuEQ §D~'Èµíú³~^µGüí¢Ú4™¶vWş†(·PøÍÂ¼ÔÄÓü‚ˆ(K^»ÅËj³”°Y–ÖnU@Ïñ‘1~á;ÒşşŸ¿™şøÓ÷Ï?}4}øøÇÃ%)ö*.Êâöp~ÕÆT;Ø…y ½ø‚•ŞËšíŸi?L{vÿù·¼¸ìùb^¯€{FrfâšÓá¢Èƒ8•½`˜ıŒ­¿”ËW#Œ«ERöò0]$‰f}–£.¯°°—$i¶öcáïšG÷æçaĞ¨àÅÛËbTgÚ‘Ödx `IÁjC…gÙòÉ›xŞ([ğÚ»©`Âvô¹)»‚èV<z–³‚å/™FRíää[œòšÄòzà‚ß
.… ù} ]û>æqÁFâYRùFˆÿI%3N§à×§JÎNXd%E}Åbåkà NïÿôüÛéÉÇOj¬]êÌ“-B?óCàÓ–>‚/¯æ0¹AşŞn"5†&»‡¬üáÃÖ	­	p¡,ÿÂÿw?{¿ûü÷^:/»½·ÒËîSëåBíkƒ½³ŞË¾‚¯+V} ê/É´Õı«÷+ÿz•ï ıëNï£ş5Æ¾«ş¿×ÀXSÒY}ûKS3åõı°LjêXMD“Âx<3à7µ—$I°0H©]pQğrÑq™\j$µÇÏW€—$N8ê_ó
J‹ó_/ù¿‘Šÿ;òï%ÿ·:ÿwxòLc‚=7²=ù‘!?Œµ%¼¡Mï¥àC¡…ı÷qı×t”ıwêúïÍ°ÿ Ag1Jf ‡±PjFfh˜ÈpÜ¨ë¿–uı·h!ÿòoÿl¬òÿvô
(‰¨İ}şo•ıûÏ‚ößGş7ÛUç¿N …ü{ˆÿ1œ”ü» Û6‘iXØ±ıĞwId „l›:Èô­€9 ï¹HÅÿŸ(´°ÿâaeÿ€Šÿo6è‡ÄÏ)vLE[Q„i„(#ˆÒ(`½ÄÿHÅÿİ@ù÷‘ÿÛ¶•ÿïZÈ¿øÏQñ_7ĞBş}ÄHÅİ€gúÄã—ï‚ĞÃÔ&Ø5"7
©cà(0‚È6ÆL„Tü÷iBûï#ş3Uü×¨øïfƒ~8.K?ò)aAà Ğ±½Àñ,8ˆ“~ò[–zÿ§h!ÿâ?ìÚêüß	´ñŸ¡ŞÿíZÈ¿ç-ÿw¦hdy”ÙÆ…CdE± c˜³±:bì/úö‚‚…ößÇó¿+ûïTüw³A?±E}¹íz‘ÍB'r"bY,2Óq«Ÿø©úO@ù÷ÿYêüß	´ÿGÿÆWâ?ÇTòï,l…à#Ë©‹\ä0Ç‹JÁÂÈt¸‘b÷–L×1Ã,-nûbğÓÃiÍ·Ç7bâÀÁØ6ìãàV2õèà_ZØ/ñ¿­ü'àP7¢–ëó¨ßLŸ¡RDÏ$#8ŒP¨ê?¢ĞÂş{‰ÿUş×n@Åÿ7Àş)	XY¦C˜ƒ‹MÓòùÄs©„½Äÿ¶c©ø¿h!ÿ>ÿ5ÿu-äßÇı_Ë4”ü»€òï#şsLeÿ€cÁQßÜÈ÷-+ ¡a?B×1İĞw=AlEÄVñß§	-ì¿øÏq•ıw*ş»Ù öÏ|Çp<Ï§62-…CËCàûƒˆ´Ÿû¿¶Šÿ:òïåş¯òÿİ@ù÷ÿ!¤â¿N …üûˆÿ0Röß	0ˆõÛlÓt™i»ïbY>6ş¯½kİ‰£G¢ÿyÀvÙUöşÚWñ¥LF1“ı6¿Ç3@Ò(z÷Sº%è’¢â9íºÓ[}‹Â¶Ù3múïcÚŒü_åşßöüÏ2¶é¿ÏmW×­æ’¬ˆ¯&ËURN%Pê\]éıO³é¿El†ÿWÑÛõÿel†ÿWyÿÓoúo›áÿUÿô[ş/bÑ#–´WñRz
â|ï.õâJä$.qLİÖMÿ}L›‘ÿ«è¿íúÏ2¶é¿ÏmW×J>¡äÎUbŸÆdc2>¯Ö¯³ÿ÷¶şÏ26ÃÿìÿâŞòÿ ÿ_ÄşÖş/]<+WWsq•ÚÿEÂ•™î 3ö„¿Û6€ù_mFş¯±ÿ+oë?-c3ü¿†ş·ÛúOËX­%„Ñ/F{²,Ùkô¦yacM×ÙJ¼•Íi3ò•ı_·õŸ–±Mÿnù/¥07õ\O©õV\).Hõ-¬¢ÿÙlú›áÿUŞÿt[ı_Äfø•÷?ı¦ÿ±ş_åıÏÿ-câz£Ë®Wtİ
é×Q‰„ß©'ÓmİÖÿı 6#ÿ×Ğb·ü_Ä6ı÷¹ùï›Æ¦Îq7AW®Ò<Å@ÅùĞVÙÿÓ+›ş[Âføıwºÿ¿Õÿ?o3ü¿†şsÁoş_ÂføıÂ–ÿ‹X#“YšM6FïªÍ¥6o»/äØ¸!Dè€7ı÷1mFş¯²şÛòÛôßç6ä	&+S3ÍG’K¯1
›Åu±«è?¿­ÿºŒÍğÿÏÿ¾åÁÚÿ/bëù_[Zî-\]ä%èBÏÿ¦0}ú÷~wóåxû}{ü÷ÿ°ù¿ŠşßÖÿ]Æføı¿½ÿ¿Œ6â‹HäBZ)SN¹±6jÍ†Ü,qÂ´½ÿûAmFş¯¡ÿÃ¶şã2¶éÿÏmW×=w#=UCÎp ß«öØm!çl¬}÷ÃØÿcÓÿŞfø•û¿Înõ	›áÿUôÉæÿ%l†ÿWÑ~ËÿEŒRµ”‚¥"±š.Ú¢ïÔûÖ û¤G
eÓÓfäÿ*÷í–ÿ‹Ø¦ÿ>·!ÿ›7ê2õÎİW'6z1Y\M8TZçş/ÙMÿ-a3ü¿†ş3a»ÿ³ˆÍğÿ*û¿ğöü×"6Ãÿ«ìÿ²­ÿ¶Œ­“]½­%pê-Øf”(Bö[¸f‘œrÚôßÇ´ù¿Êı¿mı÷elÓŸÛ®®ïòı®ëáøç¾ã÷ùoÿ†ÊiıŸ-ÿÿ¼]=Şÿ¾|+Wu÷»üÁ§½¿®ûÃİ®^êÃ¾~¹Â§æ»Xn‘5‚¸b·æbĞHÅ¦ÑIüÓ]>õñé~¯OĞr±ÛÜ#ÅÈDMª¹	YB«©]Tm»ÛÛüôåx|8üãúúÄæãÒãûáúyĞ	ÆèR]÷)Öîjä½u…‰ƒ*×’Br®QŒİıÄ{‹Ü_ŒGEË>?¶KäC¾ø_ÀyoÇİ-½=â„ml¦P"—j•Kt6“s.cñ•ÉÄÂÆ¦B“)’dkÀÔRbê­Æ>Vá44Fësá‹ç/Î—·»ò˜¿ÿ
ŞÃşár¸ş1øelÉ+%öX›«N‹ø«Éj¤Eá–z.Úú”óÅQMÅªo¶çÖ$×ZÇnáÉTû¨[=æ³÷!å^¹¹ààÔì§â( Ub›bÏã)>VPQ5ñ¤€ĞÿÆùˆ3éM¹yH¹9¹*øŠÓó¢€é¶JYk“Óv¸¸`n²ö©«e„3¥¤Ô­ó5 â¬áªÆyÁ1D~ÉiTI=Xc¢µ9'ø¸ˆÜˆê¥!|IqÆÚ&8b®ì½#‡°ÖÄ1iÔ\jÔÚğŠis|ÇiT·ğw5¥7ç[$¢Â6¶	AY“—„`rS<ÂÃrTkŠÉÖ 3â…%Älë¾»Õ1rvòwçSO¢Mzñ‰l.Î6j¥²­ÖÆ¨ÆMkMDµĞqëZsŒ^Í`²\É¸47ªÇ_çøÏË@—$¹G"¸J’ZğTÕJ¦è3o2È˜F(˜½yCà¨ãêQ¨œKê¼¦õ®îïgÌÍiØinPN]tÙDç²"5<„BHF¥…âÕ2Aãs£*Hâ"¦™’jßJŒÖ×|Şµ[£Î~¢lÙ„bš'
§D‡¹`Gª†„¥GÃ,ïİszÅr¿;îòíåAßf¤Ót8
ZrÉŒ‚I[ê©Ò— o™äĞBPŸíÔg…D²O[Ö‚ÀŒ¢jG‚»ók^İæo÷õËœz)£ş¦ñJ%‚šPÎœtÂÁŞdÒZúgJ”'x¨EcP
 —"©„„œ ô3}Ás·Ç¹ïgÀyxn¤9‘³F jœNí@­Pí™]KšP"úëÑ{ë½ ºßw}Wóq7+º§Ã-Â7•’áS«
/t|CG>6}/Ê‰c˜ ¥As)¨ÆŒÜDÏr`Æ!
¥¿ ÛÚûx0è4G±´èº³aáØ‹©Ğ‘Á4Á9	‰§±äi"´•.µvEµz:úšzÄ|à’¯s|}
1æà
êoM©2z”oc‘4mŠş^T"Úè´ƒ«,ŞŒ·ºíè°¾ûlš‚‹…®?zÕC¾×Û÷qœ‡qtãñ’¥‡ˆN“( %MdÔş“Ó4íŞï=cüŠä6Ÿ“Sçq'ÿ”ª®[Ï3Ú÷ ‘¡<~
ø!ètf£çÆ¨¯Ğ~¹wÓCÃ„+b/xó}›ç4ìÌ),òä8 ÖÒXT;­líÉMHcø®!°iŠæ½+0/hİèşğe?££ÿ4ÖTÁüš–¶«µ!Âk½‡ûi„PèŞÚ2Ír—…ĞáŠñI¥ÆæåágLzj´ñ“ÈØ€R‘¢±£AÍñQàS¡€°kñ…=yæSbœDÛQ+
§(h1S,ÑÇ”~ 9w÷73ÊÍëÈ†M+Q2èœØ:Ê¡:“øâú›^êF3ÉGĞ|×+Z±OT9îB|‹ç­änŞ,M¨ŠhV LïÆ¢¦(şj£:vaÇ2íÜÀ9@(#ÜÀíÇ6®¡ ¿ êk<ì¿İ·Ëã½›Ñğ|Î»±J ÊÜej!”9ˆ@›²ÛzkT=y4Î)[ÄôbBƒ‹’!Ú¬A·(6â<^Ùâj¦1ìœwAà|Vß ŒPP¹ÁM!Æª"äíÔ‹ìHåÁ,]/É+*Úpbí¯lÜ½fŒ:wŒe«6qŠJv(ĞˆZÈÏRbÆ7$…”Îºªƒ¡ÁÑPàÅJ!Šhz¶½b8ñõ9Í~2óS6„2„Î™O¤Q¼;İÌ(ÂêQ§s$8 1ä"§„hC!GĞ˜c{Áõ¯ş5§rŸÇ}Fˆs@{$FÈ¡Y)£0÷ ™Ü³j˜ÎÓ{«U¼àù+ßŞ>ä}œQ~Œ=G6G¨÷..A‡'U­®CB°:¯d	s‡F1ÁõŞ.ê¯¸ö_¹êá|]eº7G\?eehF¤WÅyê5®2–LƒFÉep)%) r¢šPw¡Õ2êõ¥XÈM&™/nwåü¿ô:æLı}dh¡ŠÊÕ¥†.
i¦¾£M$“MÆ4ÈûéDùÑs-Z²7W4î‰p¢K˜~à˜è™òè	1UÁß;	´¼°@6cÇƒQØ1óòô,9sãÚKĞ¤à0|äÊZq-ê'4»ª¿£ã¿O³’ ã1³ªŞÂSÔËpFö±Ï¾øàĞT}yFjB¥b4şªÙ»oİ‚¥Y (z1>†ÚxòLì­e¥‡şnÉ\"ôt4‘¶.PDÓwÏXjĞl[Bü
È+5€Jg.ß1øNøòaÿû\Ÿ<Ï
|ìÅf:A0'„cÑ”!7ÒxÛÍd­ty#5~¿5ÅÅñ/Í_“Kuça'd.T|eÁ|4­õU2Ì€àØĞ£ütí°¶qÉ¥˜Aa­À%@íE ´ëÅ¿ÛÍeÓÃ×#Îşaÿx„}7“şë1çbĞ²,è0L—gIã)WĞk‘‘´‡·—ÈñÁ%ËŞƒ¶4”uMPÛAKĞÎ”¶[¸›m¶Ùf›m¶ÙÉşÛì‡© ø 