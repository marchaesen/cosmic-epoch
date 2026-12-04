#!/bin/bash

submodules=".\
 libcosmic\
 cosmic-applets\
 cosmic-app-library\
 cosmic-bg\
 cosmic-comp\
 cosmic-edit\
 cosmic-files\
 cosmic-greeter\
 cosmic-icons\
 cosmic-idle\
 cosmic-launcher\
 cosmic-notifications\
 cosmic-osd\
 cosmic-panel\
 cosmic-randr\
 cosmic-screenshot\
 cosmic-session\
 cosmic-settings\
 cosmic-settings-daemon\
 cosmic-theme-editor\
 cosmic-store\
 cosmic-term\
 cosmic-osk\
 cosmic-viewer\
 cosmic-player\
 cosmic-monitor\
 cosmic-sound-theme\
 pop-launcher\
 tweaks\
 clipboard-manager\
 cosmic-wallpapers\
 cosmic-workspaces-epoch\
 xdg-desktop-portal-cosmic\
 system76-power\
 cosmic-initial-setup\
 cedilla\
"

# Set notop=1 to skip the top-level repo (.) and only visit the submodules.
if [[ $notop == 1 ]]; then
  submodules=${submodules#. }
fi

# Append submodules nested inside the listed ones (e.g. libcosmic/iced), right
# after their parent. Set nonested=1 to only visit the listed repos.
if [[ $nonested != 1 ]]; then
  all=""
  for d in $submodules; do
    all="$all $d"
    [[ $d == . ]] && continue
    for n in $(git -C "$d" submodule foreach --recursive --quiet 'echo "$displaypath"'); do
      all="$all $d/$n"
    done
  done
  submodules=$all
fi

for d in $submodules; do
  d="${d%/}"
  pushd "$d" > /dev/null
  if [[ $noechodir == 1 ]]; then
    output=$(eval unbuffer $command)
    if [[ $output != "" ]]; then
      echo -e "\e[4m$d\e[0m"
      echo "$output"
    fi
  else
    #echo $d
    echo -en "\e[4m$d\e[0m"
    eval unbuffer $command
  fi
  popd > /dev/null
done


