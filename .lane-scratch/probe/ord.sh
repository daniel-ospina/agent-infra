#!/bin/bash
f=1; echo hi 2>> "$f" > /dev/null
echo hi > /dev/null 2>> "$f"
