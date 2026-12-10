#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Some SwiftPM versions omit the framework search path for Command Line Tools.
if developer_dir=$(xcode-select -p 2>/dev/null) && [[ "$developer_dir" == */CommandLineTools ]]; then
    testing_frameworks="$developer_dir/Library/Developer/Frameworks"
    if [[ -d "$testing_frameworks/Testing.framework" ]]; then
        exec swift test --disable-xctest -Xswiftc -F -Xswiftc "$testing_frameworks" \
            -Xlinker -F -Xlinker "$testing_frameworks" \
            -Xlinker -rpath -Xlinker "$testing_frameworks" \
            -Xlinker -rpath -Xlinker "$developer_dir/Library/Developer/usr/lib" "$@"
    fi
fi
exec swift test "$@"
