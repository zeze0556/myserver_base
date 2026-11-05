#!/bin/bash
SCRIPTDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

"$SCRIPTDIR/../mirrors/update.sh"
"$SCRIPTDIR/watch_kernel.sh" 6.18 compile_kernel
