#!/usr/bin/env bash
# Checks that the web app a deployed Secretli serves is, file for file, an
# image that secretli/web's CI built from its main branch and signed.
#
# The web app does the encrypting, so whoever changes it on its way to the
# visitor can read secrets. This notices a change to what everybody gets, in
# the cluster or in front of it. It does not notice one that only some
# visitors get, nor one that went through the repository.
#
#   web-files.sh   (needs docker, cosign, curl and python3)
#
#   SMOKE_URL     the Secretli to check (default https://secretli.app)
#   WEB_TAGS      the image tags to compare with, newest first, instead of
#                 the latest five published
set -euo pipefail

URL="${SMOKE_URL:-https://secretli.app}"
IMAGE=secretli/web
SIGNER="https://github.com/$IMAGE/.github/workflows/ci.yml@refs/heads/main"
ISSUER=https://token.actions.githubusercontent.com
pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1" >&2; exit 1; }

work="$(mktemp -d)"
container=
trap '[ -z "$container" ] || docker rm "$container" > /dev/null; rm -rf "$work"' EXIT
get() { curl -fsS --max-time 60 -H 'Cache-Control: no-cache' -o "$2" "$URL$1"; }

# The tags Flux deploys carry the time of the build, so they sort by it.
published() {
  local token
  token="$(curl -fsS "https://ghcr.io/token?scope=repository:$IMAGE:pull" | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
  TOKEN="$token" IMAGE="$IMAGE" python3 - << 'PY'
import json, os, re, urllib.request

url, tags = f"https://ghcr.io/v2/{os.environ['IMAGE']}/tags/list?n=1000", []
while url:
    request = urllib.request.Request(url, headers={"Authorization": "Bearer " + os.environ["TOKEN"]})
    with urllib.request.urlopen(request, timeout=30) as answer:
        tags += json.load(answer)["tags"]
        following = re.search(r'<([^>]+)>; *rel="next"', answer.headers.get("Link", ""))
    url = following and urllib.request.urljoin(url, following[1])
print(*sorted((t for t in tags if re.fullmatch(r"\d{8}-\d{6}-[0-9a-f]{7}", t)), reverse=True)[:5])
PY
}

get / "$work/index.html" || fail "$URL does not answer"

# After a merge the site may still be a build or two behind.
found=
for tag in ${WEB_TAGS:-$(published)}; do
  docker pull -q --platform linux/amd64 "ghcr.io/$IMAGE:$tag" > /dev/null
  container="$(docker create --platform linux/amd64 "ghcr.io/$IMAGE:$tag")"
  docker cp -q "$container:/usr/share/nginx/html" "$work/$tag"
  docker rm "$container" > /dev/null
  container=
  if cmp -s "$work/index.html" "$work/$tag/index.html"; then
    found="$tag"
    break
  fi
done
[ -n "$found" ] || fail "the index $URL serves is in none of the latest images of $IMAGE"
pass "the index is the one of $IMAGE:$found"

digest="$(docker image inspect --format '{{index .RepoDigests 0}}' "ghcr.io/$IMAGE:$found")"
cosign verify --certificate-identity "$SIGNER" --certificate-oidc-issuer "$ISSUER" "$digest" > /dev/null 2> "$work/cosign" ||
  fail "$digest is not signed by $SIGNER: $(tail -n 1 "$work/cosign")"
pass "that image is signed by $IMAGE's CI on main"

count=0
while IFS= read -r file; do
  path="${file#"$work/$found"}"
  case "$path" in
    /index.html) continue ;; # compared above
    /50x.html) continue ;;   # nginx' own, not part of the app
  esac
  get "$path" "$work/live" || fail "$URL does not serve $path"
  cmp -s "$file" "$work/live" || fail "$URL$path is not the file of $IMAGE:$found"
  count=$((count + 1))
done < <(find "$work/$found" -type f | sort)
[ "$count" -gt 5 ] || fail "only $count files in $IMAGE:$found"
pass "all $count other files are that image's too"

# A security.txt past its date is void, so it is renewed a month before.
security="$work/$found/.well-known/security.txt"
if [ -f "$security" ]; then
  python3 - "$security" << 'PY' || fail "security.txt expires within 30 days: renew it in secretli/web"
import datetime, re, sys

expires = re.search(r"^Expires: *(\S+)", open(sys.argv[1]).read(), re.M | re.I)
left = datetime.datetime.fromisoformat(expires[1].replace("Z", "+00:00")) - datetime.datetime.now(datetime.timezone.utc)
sys.exit(left.days < 30)
PY
  pass "security.txt is valid for another month at least"
fi

echo "the web app at $URL is $IMAGE:$found"
