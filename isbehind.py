#!/usr/bin/python3
import sys
import subprocess

output=subprocess.check_output(['git', '-P', '-c', 'color.ui=always', 'branch', '-vv'])

if output.find(sys.argv[1].encode()) != -1:
    print(output.decode())
