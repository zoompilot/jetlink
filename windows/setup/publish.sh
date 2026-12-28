#!/usr/bin/env bash
# Puts the Jetlink-Setup.exe of a CI run on a new release of the same repository.
#   windows/setup/publish.sh <run id>             shows what it would do (dry run)
#   windows/setup/publish.sh <run id> --publish   does it
#
# The version is the Mac's; a fourth number counts our later releases of the same
# version (WINDOWS_REVISION in .github/workflows/windows.yml).
#
# The tag points at the commit that was built. It starts no workflow: release.yml
# is the only one that listens to tags, and only to "v*". The script looks again
# after the release.
set -euo pipefail

# $GH_REPO, or this clone's origin. Not what gh takes by itself: in a fork's clone
# that can be the project it came from.
REPO=${GH_REPO:-$(gh repo view "$(git remote get-url origin)" --json nameWithOwner --jq .nameWithOwner)}
# In zoompilot/jetlink "latest" stays the release with the Mac's update feed.
LATEST=true
[[ $REPO != zoompilot/jetlink ]] || LATEST=false
FILE=Jetlink-Setup.exe

die() { echo "publish.sh: $*" >&2; exit 1; }

run=${1:-} mode=${2:-}
[[ $run =~ ^[0-9]+$ && $# -le 2 && ( -z $mode || $mode == --publish ) ]] || die "usage: publish.sh <run id> [--publish]"

read -r state result event workflow commit < <(gh run view "$run" -R "$REPO" --json status,conclusion,event,workflowName,headSha \
  --jq '[.status, (.conclusion | if . == "" then "none" else . end), .event, .workflowName, .headSha] | join(" ")') || die "run $run cannot be read"
[[ "$state $result $event $workflow" == "completed success push Windows" ]] ||
  die "run $run is not a successful Windows run of a push: $state $result $event $workflow"

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
gh run download "$run" -R "$REPO" -n Jetlink-Setup -D "$dir"
(cd "$dir" && sha256sum --check --strict "$FILE.sha256")
grep -q "^[0-9a-f]\{64\}  $FILE\$" "$dir/$FILE.sha256" || die "$FILE.sha256 does not name $FILE"
sum=$(cut -d' ' -f1 "$dir/$FILE.sha256")
version=$(tr -d '\r\n' < "$dir/VERSION")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[1-9][0-9]*)?$ ]] || die "a strange version: $version"
tag=jetlink-windows-v$version

# matching-refs answers [] for no tag, and fails when it could not look
taken=$(gh api "repos/$REPO/git/matching-refs/tags/$tag" --jq "map(select(.ref == \"refs/tags/$tag\")) | length")
[[ $taken == 0 ]] || die "$REPO has the tag $tag already"

cat > "$dir/notes.md" <<NOTES
Jetlink for Windows runs comma's big driving model on this PC. The comma sends its camera pictures over USB and gets the answers back.

This is driver assistance, not self-driving. Watch the road and be ready to take over at all times.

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

Source: [$REPO at ${commit::7}](https://github.com/$REPO/tree/$commit), built by [this run](https://github.com/$REPO/actions/runs/$run).
SHA-256 of \`$FILE\`: \`$sum\`
NOTES

# git over ssh and not --target: that needs the "workflow" right when the commit's
# workflow files differ from main's. Without force, git never moves a tag.
push=(git push "git@github.com:$REPO.git" "$commit:refs/tags/$tag")
git cat-file -e "$commit^{commit}" || die "this clone does not have the commit $commit: git fetch first"
create=(gh release create "$tag" "$dir/$FILE" "$dir/$FILE.sha256" -R "$REPO" --verify-tag --prerelease=false --latest="$LATEST"
  --title "Jetlink for Windows $version" --notes-file "$dir/notes.md")

if [[ $mode != --publish ]]; then
  echo "DRY RUN, nothing is published. With --publish it runs:"
  printf ' %q' "${push[@]}"; echo
  printf ' %q' "${create[@]}"; printf '\n\n'
  ls -l "$dir"
  printf '\nThe text:\n\n'
  cat "$dir/notes.md"
  exit 0
fi

"${push[@]}"
"${create[@]}" || die "the tag $tag is there, but the release is not complete: look at https://github.com/$REPO/releases"
sleep 20
started=$(gh run list -R "$REPO" --branch "$tag" --json url --jq '.[].url')
[[ -z $started ]] || die "the release is there, but its tag started a workflow: $started"
echo "Published. The tag started no workflow in $REPO."
