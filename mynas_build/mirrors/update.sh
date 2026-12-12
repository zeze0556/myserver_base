#!/bin/bash

SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cd $SCRIPTDIR

git -C ./linux-stable.git remote update
git -C ./linux.git remote update
