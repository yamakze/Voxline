set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode_26.2.app/Contents/Developer
[[ -d "$DEVELOPER_DIR" ]] || { echo "::error::Missing $DEVELOPER_DIR"; exit 1; }
echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"
xcodebuild -version
swift --version
xcodebuild -showsdks
xcodebuild -version | awk '/Build version/ {print "xcode=" $3}' >> "$GITHUB_OUTPUT"
