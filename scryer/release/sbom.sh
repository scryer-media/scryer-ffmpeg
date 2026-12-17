#!/bin/sh
# Write the SPDX inventory of one staged build.
#
#   scryer/release/sbom.sh --target TARGET --tag TAG --created DATE
#                          --staged DIR --out FILE
#
# DIR is what stage.sh wrote for TARGET. The libraries are linked into the
# binary, where a scan of the folder cannot see them, so the inventory lists
# the pinned sources DIR/SOURCE.txt names, each at its commit. DATE is the
# released commit's, as YYYY-MM-DDThh:mm:ssZ, so the same build gives the
# same file. Needs sha256sum and jq.

set -eu

target=
tag=
created=
staged=
out=

while [ $# -gt 0 ]; do
    case "$1" in
        --target) target=$2; shift 2 ;;
        --tag) tag=$2; shift 2 ;;
        --created) created=$2; shift 2 ;;
        --staged) staged=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$target" ] && [ -n "$tag" ] && [ -n "$created" ] && [ -n "$staged" ] && [ -n "$out" ] || {
    echo "usage: sbom.sh --target TARGET --tag TAG --created DATE --staged DIR --out FILE" >&2
    exit 2
}
binary=ffmpeg
[ -f "$staged/$binary" ] || binary=ffmpeg.exe
for f in "$binary" SOURCE.txt; do
    [ -f "$staged/$f" ] || { echo "$target: $staged/$f is missing" >&2; exit 1; }
done

# The source lines are the ones that end in a commit id: name, URL, tag
# ("-" for a source fetched by commit alone) and commit.
awk 'NF == 4 && $2 ~ /^https:/ && $4 ~ /^[0-9a-f]+$/ && length($4) == 40' "$staged/SOURCE.txt" |
    jq -R 'split(" ") | {name: .[0], url: .[1], commit: .[3],
                         version: (if .[2] == "-" then .[3] else .[2] end)}' |
    jq -s --arg target "$target" --arg tag "$tag" --arg created "$created" --arg binary "$binary" \
        --arg sha256 "$(sha256sum "$staged/$binary" | cut -d' ' -f1)" '
        def location: "git+\(.url)@\(.commit)";
        if length == 0 then error("SOURCE.txt names no sources") else . end |
        "https://github.com/scryer-media/scryer-ffmpeg" as $repository |
        {
          spdxVersion: "SPDX-2.3",
          dataLicense: "CC0-1.0",
          SPDXID: "SPDXRef-DOCUMENT",
          name: "scryer-ffmpeg-\($tag[1:])-\($target)",
          documentNamespace: "\($repository)/releases/download/\($tag)/scryer-ffmpeg-\($target).spdx.json#\($sha256)",
          creationInfo: {created: $created, creators: ["Organization: scryer-media", "Tool: scryer/release/sbom.sh"]},
          packages: ([{
            SPDXID: "SPDXRef-ffmpeg",
            name: "scryer-ffmpeg",
            versionInfo: $tag[1:],
            packageFileName: $binary,
            downloadLocation: "git+\($repository)@\($tag)",
            filesAnalyzed: false,
            checksums: [{algorithm: "SHA256", checksumValue: $sha256}],
            licenseDeclared: "GPL-3.0-or-later",
            primaryPackagePurpose: "APPLICATION"
          }] + map({
            SPDXID: "SPDXRef-source-\(.name | gsub("[^A-Za-z0-9.-]"; "-"))",
            name: .name,
            versionInfo: .version,
            downloadLocation: location,
            filesAnalyzed: false,
            externalRefs: [{
              referenceCategory: "PACKAGE-MANAGER",
              referenceType: "purl",
              referenceLocator: "pkg:generic/\(.name | @uri)@\(.version | @uri)?vcs_url=\(location | @uri)"
            }]
          })),
          relationships: ([{
            spdxElementId: "SPDXRef-DOCUMENT",
            relationshipType: "DESCRIBES",
            relatedSpdxElement: "SPDXRef-ffmpeg"
          }] + map({
            spdxElementId: "SPDXRef-ffmpeg",
            relationshipType: "DEPENDS_ON",
            relatedSpdxElement: "SPDXRef-source-\(.name | gsub("[^A-Za-z0-9.-]"; "-"))"
          }))
        }' > "$out"
echo "wrote $out"
