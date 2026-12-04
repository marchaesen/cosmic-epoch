command='echo ""; git --no-pager -c color.ui=always log --stat $(git branch --show-current)..origin/$(git branch --show-current)' nonested=1 ./common.sh | less +F -R -X -F --exit-follow-on-close
