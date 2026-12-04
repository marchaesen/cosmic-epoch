{
  git fetch original
  #command="git fetch" ./common.sh | less +G -R -X
  command="echo ""; git fetch" nonested=1 ./common.sh
} | less +F -R -X -F --exit-follow-on-close
