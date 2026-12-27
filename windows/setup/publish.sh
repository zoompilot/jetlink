#!/usr/bin/env bash
# Puts the Jetlink-Setup.exe of a CI run on a new pre-release of pnw-pilot.
#   windows/setup/publish.sh <run id>             shows what it would do (dry run)
#   windows/setup/publish.sh <run id> --publish   does it
#
# The tag starts no workflow in pnw-pilot: on 2026-12-27 none there had a tag,
# create, delete or release trigger, and every push trigger named its branches.
# The script looks again after the release.
set -euo pipefail

SOURCE=dirkpetersen/jetlink
TARGET=dirkpetersen/pnw-pilot
FILE=Jetlink-Setup.exe

die() { echo "publish.sh: $*" >&2; exit 1; }

run=${1:-} mode=${2:-}
[[ $run =~ ^[0-9]+$ && $# -le 2 && ( -z $mode || $mode == --publish ) ]] || die "usage: publish.sh <run id> [--publish]"

read -r state result event workflow commit < <(gh run view "$run" -R "$SOURCE" --json status,conclusion,event,workflowName,headSha \
  --jq '[.status, (.conclusion | if . == "" then "none" else . end), .event, .workflowName, .headSha] | join(" ")') || die "run $run cannot be read"
[[ "$state $result $event $workflow" == "completed success push Windows" ]] ||
  die "run $run is not a successful Windows run of a push: $state $result $event $workflow"

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
gh run download "$run" -R "$SOURCE" -n Jetlink-Setup -D "$dir"
(cd "$dir" && sha256sum --check --strict "$FILE.sha256")
grep -q "^[0-9a-f]\{64\}  $FILE\$" "$dir/$FILE.sha256" || die "$FILE.sha256 does not name $FILE"
sum=$(cut -d' ' -f1 "$dir/$FILE.sha256")
version=$(tr -d '\r\n' < "$dir/VERSION")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "a strange version: $version"
tag=jetlink-windows-v$version

# matching-refs answers [] for no tag, and fails when it could not look
taken=$(gh api "repos/$TARGET/git/matching-refs/tags/$tag" --jq "map(select(.ref == \"refs/tags/$tag\")) | length")
[[ $taken == 0 ]] || die "$TARGET has the tag $tag already"

cat > "$dir/notes.md" <<NOTES
Jetlink for Windows runs comma's big driving model on this PC. The comma sends its camera pictures over USB and gets the answers back.

This is a test version. Watch the road and be ready to take over at all times.

**You need**
- Windows 11, 64-bit (not Arm)
- an NVIDIA graphics card, RTX 20 series or newer, with driver 580 or newer
- a USB 3 port and cable, and 5 GB of free disk space

**Install**
Download \`$FILE\`, open it, and click Install. The setup needs no administrator. To update, open the newer file the same way: your models and settings stay.
The comma needs a USB driver, which is part of Windows. A comma with a new version gets it by itself. For an older one Jetlink opens a window when you plug it in, and that step needs the approval of an administrator, once.

**The program is not signed**
Windows or the security software of the PC can warn about it or refuse it. If it is refused, stop and ask the person who manages the PC. Do not turn security software off for it.

**What it downloads at its first start**
- the driving model, from the servers where comma publishes its models (gitlab.com and huggingface.co), and the list of models from github.com
- TensorRT, from NVIDIA (pypi.nvidia.com)

**Licence**
Jetlink is free software under the MIT licence. TensorRT is not part of this download: it comes from NVIDIA, under NVIDIA's licence.

Source: [$SOURCE at ${commit::7}](https://github.com/$SOURCE/tree/$commit), built by [this run](https://github.com/$SOURCE/actions/runs/$run).
SHA-256 of \`$FILE\`: \`$sum\`
NOTES

create=(gh release create "$tag" "$dir/$FILE" "$dir/$FILE.sha256" -R "$TARGET" --prerelease --latest=false
  --title "Jetlink for Windows $version" --notes-file "$dir/notes.md")

if [[ $mode != --publish ]]; then
  echo "DRY RUN, nothing is published. With --publish it runs:"
  printf ' %q' "${create[@]}"; printf '\n\n'
  ls -l "$dir"
  printf '\nThe text:\n\n'
  cat "$dir/notes.md"
  exit 0
fi

"${create[@]}"
sleep 20
started=$(gh run list -R "$TARGET" --branch "$tag" --json url --jq '.[].url')
[[ -z $started ]] || die "the release is there, but its tag started a workflow: $started"
echo "Published. The tag started no workflow in $TARGET."
