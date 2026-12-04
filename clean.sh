sudo rm -rf cosmic-sysext
# nonested=1: nested submodules are cleaned by the recursive foreach below
command="echo ""; git clean -dfx ." nonested=1 ./common.sh
command="echo ""; git submodule foreach --recursive git clean -dfx ." nonested=1 ./common.sh
