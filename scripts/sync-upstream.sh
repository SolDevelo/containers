#!/usr/bin/env bash
# sync-upstream.sh - Sync upstream changes into soldevelo/ images.
#
# Auto-discovers every soldevelo/<image>/<version>/<os>/Dockerfile and maps it
# to the corresponding bitnami/<image>/<version>/<os> path in the upstream repo.
# No manual mapping is needed - new images are picked up automatically.
#
# Usage:
#   ./scripts/sync-upstream.sh           # show what has changed
#   ./scripts/sync-upstream.sh apply     # create a branch and auto-merge everything
#
# Merge strategy for each changed image:
#   Dockerfile                 - our copyright header + description/documentation/
#                                source/vendor labels kept; everything else from upstream.
#   all subdirectories         - file-by-file (prebuildfs/, rootfs/, and any others):
#       new file in upstream   - added to ours
#       header-only diff       - header kept, upstream content applied
#       functional diff        - 3-way merge attempted; kept ours only on conflict
#       our file not upstream  - kept as-is (our intentional addition)
#       stale .sha256 in checksums/ - removed only when upstream still has a checksums dir
#   tags-info.yaml             - patch version updated; revision reset to 0
#
# The 3-way merge ancestor is the upstream commit an image was last synced to,
# recorded per image in scripts/upstream-sync-base.txt and updated by apply mode.
# When adding a new image by hand, add a line with the upstream commit it was
# copied from; without one, differing files are flagged for manual review.

set -euo pipefail
trap 'echo "ERROR: sync-upstream.sh failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

REPO_ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cd "$REPO_ROOT"

MODE="${1:-diff}"
BITNAMI_REMOTE="bitnami"
BITNAMI_REPO="https://github.com/bitnami/containers.git"
SYNC_BASE_FILE="scripts/upstream-sync-base.txt"

# ---------------------------------------------------------------------------
# Python script: merge upstream file while preserving our leading comment header.
# Works for both Dockerfiles and shell scripts.
# For Dockerfiles also preserves specific OCI label values.
# ---------------------------------------------------------------------------
MERGE_FILE_PY='
import sys, re

our_path, upstream_path, file_type = sys.argv[1], sys.argv[2], sys.argv[3]

with open(our_path) as f:
    our_lines = f.readlines()
with open(upstream_path) as f:
    upstream_lines = f.readlines()

# --- Extract our copyright header (shebang + comment lines through SPDX)
def extract_header(lines):
    result = []
    for line in lines:
        result.append(line)
        if line.startswith("# SPDX-License-Identifier:"):
            return result
    # fallback: no SPDX found - use all leading # lines
    result = []
    for line in lines:
        if line.startswith("#"):
            result.append(line)
        elif line.strip() == "" and not result:
            continue
        else:
            break
    return result
our_header = extract_header(our_lines)
while our_header and our_header[-1].strip() == "":
    our_header.pop()

# --- For Dockerfiles: also preserve specific OCI label values
preserve = {}
if file_type == "dockerfile":
    def get_label(lines, key):
        for line in lines:
            m = re.search(r"org\.opencontainers\.image\." + key + r"=\"([^\"]*)\"", line)
            if m:
                return m.group(1)
        return None
    preserve = {k: get_label(our_lines, k)
                for k in ("description", "documentation", "source", "vendor")}

# --- Skip upstream copyright header (through SPDX line)
start = 0
for i, line in enumerate(upstream_lines):
    if line.startswith("# SPDX-License-Identifier:"):
        start = i + 1
        break
if start == 0:
    # fallback: skip all leading # lines
    for i, line in enumerate(upstream_lines):
        if line.strip() and not line.startswith("#"):
            start = i
            break
sys.stdout.writelines(our_header)
for line in upstream_lines[start:]:
    for key, val in preserve.items():
        if val and "org.opencontainers.image." + key + "=" in line:
            line = re.sub(
                r"(org\.opencontainers\.image\." + key + r"=\")[^\"]*(\"\s*)",
                r"\g<1>" + val + r"\2",
                line,
            )
    sys.stdout.write(line)
'

# ---------------------------------------------------------------------------
# Python helper: return the functional content (everything after the leading
# comment header block) so we can compare without header noise.
# ---------------------------------------------------------------------------
STRIP_HEADER_PY='
import sys

with open(sys.argv[1]) as f:
    lines = f.readlines()
i = 0
for i, line in enumerate(lines):
    if line.startswith("# SPDX-License-Identifier:"):
        i += 1
        break
else:
    # fallback: skip all leading # and blank lines
    i = 0
    while i < len(lines) and (lines[i].startswith("#") or lines[i].strip() == ""):
        i += 1
sys.stdout.writelines(lines[i:])
'

# ---------------------------------------------------------------------------
# Python helper: union diff merge - used when no git ancestor is available.
# Takes (our_path, upstream_path) and merges by:
#   - Lines only in ours (our intentional additions) - KEEP
#   - Lines only in upstream, or changed in upstream - take upstream
# This preserves custom RUN/COPY additions even without git history.
# ---------------------------------------------------------------------------
UNION_DIFF_PY='
import sys, difflib

with open(sys.argv[1]) as f:
    our_lines = f.readlines()
with open(sys.argv[2]) as f:
    upstream_lines = f.readlines()

result = []
matcher = difflib.SequenceMatcher(None, our_lines, upstream_lines, autojunk=False)
for tag, i1, i2, j1, j2 in matcher.get_opcodes():
    if tag in ("equal", "replace", "insert"):
        result.extend(upstream_lines[j1:j2])
    elif tag == "delete":
        # Lines only in ours - our intentional additions, keep them
        result.extend(our_lines[i1:i2])
sys.stdout.writelines(result)
'

# ---------------------------------------------------------------------------
# Python helper: extract just the leading comment header block from a file.
# Used to rebuild a file after 3-way merge: our header + merged body.
# ---------------------------------------------------------------------------
EXTRACT_HEADER_PY='
import sys
with open(sys.argv[1]) as f:
    lines = f.readlines()
end = 0
for i, line in enumerate(lines):
    if line.startswith("# SPDX-License-Identifier:"):
        end = i + 1
        break
if end == 0:
    # fallback: all leading # and blank lines
    while end < len(lines) and (lines[end].startswith("#") or lines[end].strip() == ""):
        end += 1
header = lines[:end]
while header and header[-1].strip() == "":
    header.pop()
sys.stdout.writelines(header)
'

# ---------------------------------------------------------------------------
# Python helper: replace COMPONENTS=(...) block in target Dockerfile with the
# upstream block. This prevents stale component versions when 3-way merge keeps
# older local values on unchanged upstream hunks.
# Takes (upstream_file, target_file_to_patch) and writes result to stdout.
# ---------------------------------------------------------------------------
PATCH_COMPONENTS_FROM_UPSTREAM_PY='
import sys

upstream_path, target_path = sys.argv[1], sys.argv[2]

with open(upstream_path) as f:
  upstream = f.read()
with open(target_path) as f:
  target = f.read()

def find_components_block(content):
  lines = content.splitlines(True)
  start = -1
  end = -1
  for i, line in enumerate(lines):
    if "COMPONENTS=(" in line:
      start = i
      break
  if start == -1:
    return None
  for j in range(start, len(lines)):
    if lines[j].strip().startswith(") ;"):
      end = j
      break
  if end == -1:
    return None
  return (start, end + 1, lines)

u = find_components_block(upstream)
t = find_components_block(target)

if u and t:
  us, ue, ul = u
  ts, te, tl = t
  target = "".join(tl[:ts] + ul[us:ue] + tl[te:])

sys.stdout.write(target)
'

# ---------------------------------------------------------------------------
# Python helper: replace print_image_welcome_page() in target with the one
# from our source file. Used for libbitnami.sh to preserve SolDevelo messages.
# Takes (our_source_file, target_file_to_patch) and writes result to stdout.
# Exits non-zero when the function is missing in either file.
# ---------------------------------------------------------------------------
PATCH_WELCOME_FUNCTION_PY='
import sys, re

our_path, target_path = sys.argv[1], sys.argv[2]

with open(our_path) as f:
  our = f.read()
with open(target_path) as f:
  target = f.read()

func_re = re.compile(r"(?ms)^print_image_welcome_page\(\)\s*\{.*?^\}")

our_match = func_re.search(our)
target_match = func_re.search(target)

if not our_match or not target_match:
  sys.exit(2)

patched = target[:target_match.start()] + our_match.group(0) + target[target_match.end():]
sys.stdout.write(patched)
'

# ---------------------------------------------------------------------------
# Python helper: patch our OCI label values into an already-merged Dockerfile.
# Takes (source_of_our_labels, target_file_to_patch) and writes result to stdout.
# Used after a 3-way merge so our description/documentation/source/vendor survive.
# ---------------------------------------------------------------------------
PATCH_LABELS_PY='
import sys, re

our_path, target_path = sys.argv[1], sys.argv[2]

with open(our_path) as f:
    our_lines = f.readlines()
with open(target_path) as f:
    content = f.read()

def get_label(lines, key):
    for line in lines:
        m = re.search(r"org\.opencontainers\.image\." + key + r"=\"([^\"]*)\"", line)
        if m:
            return m.group(1)
    return None

for key in ("description", "documentation", "source", "vendor"):
    val = get_label(our_lines, key)
    if val:
        content = re.sub(
            r"(org\.opencontainers\.image\." + key + r"=\")[^\"]*(\"|\\\n)",
            r"\g<1>" + val + r"\2",
            content,
        )

sys.stdout.write(content)
'

# ---------------------------------------------------------------------------
# Python helper: normalize volatile upstream-owned fields in a stripped Dockerfile
# to the same values that appear in upstream, so git merge-file does not see
# a conflict on those lines (IMAGE_REVISION, APP_VERSION, image.created, etc.).
# Reads target from sys.argv[1], upstream reference from sys.argv[2]; writes stdout.
# ---------------------------------------------------------------------------
NORMALIZE_VOLATILE_PY='
import sys, re

target_path, upstream_path = sys.argv[1], sys.argv[2]

with open(upstream_path) as f:
  upstream = f.read()
with open(target_path) as f:
  content = f.read()

# Fields that upstream always owns - normalize ours/ancestor to upstream values
# so 3-way merge does not preserve stale values from our branch.
volatile_patterns = [
  r"IMAGE_REVISION=\"[^\"]*\"",
  r"APP_VERSION=\"[^\"]*\"",
  r"org\.opencontainers\.image\.created=\"[^\"]*\"",
  r"org\.opencontainers\.image\.version=\"[^\"]*\"",
  r"org\.opencontainers\.image\.base\.name=\"[^\"]*\"",
]

for pattern in volatile_patterns:
  m = re.search(pattern, upstream)
  if m:
    content = re.sub(pattern, m.group(0), content)

# Component archive entries in COMPONENTS=(...) are upstream-owned.
# Pattern: "pkg-name-X.Y.Z-N-linux-${OS_ARCH}-debian-12"
comp_re = re.compile(
  r"\"([a-zA-Z][a-zA-Z0-9_-]*?-\d+\.\d+\.\d+)-(\d+)(-(?:linux|aarch64)-[^\"]+)\""
)
upstream_comps = {}
for m in comp_re.finditer(upstream):
  key = (m.group(1), m.group(3))
  upstream_comps[key] = m.group(0)

def _norm_comp(match):
  return upstream_comps.get((match.group(1), match.group(3)), match.group(0))

content = comp_re.sub(_norm_comp, content)

sys.stdout.write(content)
'

# ---------------------------------------------------------------------------
# Python script: update tags-info.yaml after a version bump.
# Replaces X.Y.Z patch-version entries with the new version; resets revision.
# ---------------------------------------------------------------------------
UPDATE_TAGS_PY='
import sys, re

tags_path, new_ver = sys.argv[1], sys.argv[2]

with open(tags_path) as f:
    content = f.read()

# Reset revision counter
content = re.sub(r"^revision:\s*\d+", "revision: 0", content, flags=re.MULTILINE)

# Update rolling-tags entries that start with X.Y.Z.
# Handles both plain tags (e.g. 8.2.0) and suffixed tags (e.g. 8.2.0-debian-12).
content = re.sub(
  r"(^\s*-\s*\"?)(\d+\.\d+\.\d+)([^\"\n]*)(\"?\s*$)",
  lambda m: m.group(1) + new_ver + m.group(3) + m.group(4),
    content,
    flags=re.MULTILINE,
)

with open(tags_path, "w") as f:
    f.write(content)
'

# ---------------------------------------------------------------------------
# Python script: bump the revision counter in tags-info.yaml by 1.
# Used when upstream content changes but the version number stays the same.
# ---------------------------------------------------------------------------
BUMP_REVISION_PY='
import sys, re

tags_path = sys.argv[1]

with open(tags_path) as f:
    content = f.read()

def bump(m):
    return "revision: " + str(int(m.group(1)) + 1)
content = re.sub(r"^revision:\s*(\d+)", bump, content, flags=re.MULTILINE)

with open(tags_path, "w") as f:
    f.write(content)
'

# ---------------------------------------------------------------------------
# Python helper: sync docker-compose.yml from upstream, replacing
# bitnami/{image_name} with soldevelo/{image_name} in image: fields.
# For any other bitnami/ image in the file, keeps the soldevelo/ reference
# (with its tag) that our copy uses for it.
# Takes (upstream_path, image_name, [local_path]) and writes result to stdout.
# ---------------------------------------------------------------------------
PATCH_COMPOSE_IMAGE_PY='
import sys, re

upstream_path, image_name = sys.argv[1], sys.argv[2]
local_path = sys.argv[3] if len(sys.argv) > 3 else None

with open(upstream_path) as f:
    upstream_lines = f.readlines()

# --- If a local file exists, transplant its leading comment header (same
#     logic as MERGE_FILE_PY) so we never overwrite the SolDevelo copyright.
our_header = []
if local_path:
    try:
        with open(local_path) as f:
            our_header = []
            for line in f:
                our_header.append(line)
                if line.startswith("# SPDX-License-Identifier:"):
                    break
            else:
                # fallback: no SPDX - use all leading # lines
                our_header2 = []
                for line in our_header:
                    if line.startswith("#"):
                        our_header2.append(line)
                    elif line.strip() == "" and not our_header2:
                        continue
                    else:
                        break
                our_header = our_header2
        while our_header and our_header[-1].strip() == "":
            our_header.pop()
    except OSError:
        pass

# --- Skip upstream copyright header (through SPDX line)
start = 0
for i, line in enumerate(upstream_lines):
    if line.startswith("# SPDX-License-Identifier:"):
        start = i + 1
        break
if start == 0:
    # fallback: skip all leading # lines
    for i, line in enumerate(upstream_lines):
        if line.strip() and not line.startswith("#"):
            start = i
            break

upstream_body = "".join(upstream_lines[start:])

# Replace bitnami/{image_name} with soldevelo/{image_name} in image: fields.
# Handles optional docker.io/ registry prefix.
# Uses \x27 for single-quote so the literal can live inside a bash single-quoted string.
upstream_body = re.sub(
    r"(image:\s*[\x27\"]?(?:docker\.io/)?)bitnami/(" + re.escape(image_name) + r")",
    r"\1soldevelo/\2",
    upstream_body,
)

# Keep our references to other images, e.g. soldevelo/kafka in the schema-registry
# example: the bitnami/ ones are no longer on Docker Hub. When our file has several
# references to the same image, they are matched in order.
IMAGE_RE = re.compile(
    r"(image:\s*[\x27\"]?)((?:docker\.io/)?(bitnami|soldevelo)/([^:\s\x27\"]+)(?::[^\s\x27\"]+)?)"
)
our_refs = {}
if local_path:
    try:
        with open(local_path) as f:
            for m in IMAGE_RE.finditer(f.read()):
                if m.group(3) == "soldevelo":
                    our_refs.setdefault(m.group(4), []).append(m.group(2))
    except OSError:
        pass

def keep_our_ref(m):
    refs = our_refs.get(m.group(4))
    if m.group(3) != "bitnami" or not refs:
        return m.group(0)
    return m.group(1) + (refs.pop(0) if len(refs) > 1 else refs[0])

upstream_body = IMAGE_RE.sub(keep_our_ref, upstream_body)

sys.stdout.writelines(our_header)
sys.stdout.write(upstream_body)
'

# ---------------------------------------------------------------------------
# Auto-discover: find all soldevelo/<image>/<version>/<os> dirs with Dockerfiles.
# The upstream path is obtained by replacing the 'soldevelo/' prefix with 'bitnami/'.
# ---------------------------------------------------------------------------
discover_local_dirs() {
  find soldevelo -maxdepth 4 -name 'Dockerfile' \
    | sed 's|/Dockerfile$||' \
    | sort
}

# ---------------------------------------------------------------------------
# Helper: extract the upstream directory from a local path
# ---------------------------------------------------------------------------
upstream_of() { echo "$1" | sed 's|^soldevelo/|bitnami/|'; }

# ---------------------------------------------------------------------------
# Helper: print the upstream commit this image was last synced to, or nothing
# when it is not recorded or cannot be fetched. This must be the merge ancestor:
# with a newer commit, upstream changes made between the last sync and that
# commit look like our own edits and are silently dropped.
# Only the SHA goes to stdout (callers capture it); messages go to stderr.
# ---------------------------------------------------------------------------
sync_base_of() {
  local local_dir="$1" sha
  sha=$(awk -v d="$local_dir" '$1 == d {print $2}' "$SYNC_BASE_FILE" 2>/dev/null || true)
  if [[ -z "$sha" ]]; then
    echo "   ! no sync base recorded for ${local_dir} in ${SYNC_BASE_FILE}" >&2
    return 0
  fi

  if ! git cat-file -e "${sha}^{commit}" 2>/dev/null; then
    # Older than the fetched history. Use --depth only in a repository that is
    # already shallow, as it would turn a full clone into a shallow one.
    local depth=()
    [[ "$(git rev-parse --is-shallow-repository)" == "true" ]] && depth=(--depth=1)
    if ! git fetch "$BITNAMI_REMOTE" "$sha" "${depth[@]}" --quiet >&2; then
      echo "   ! could not fetch sync base ${sha} for ${local_dir}" >&2
      return 0
    fi
  fi
  echo "$sha"
}

# ---------------------------------------------------------------------------
# Helper: record the upstream commit an image has just been synced to.
# ---------------------------------------------------------------------------
record_sync_base() {
  local local_dir="$1" sha="$2" tmp
  tmp=$(mktemp)
  { grep '^#' "$SYNC_BASE_FILE" 2>/dev/null || true
    { awk -v d="$local_dir" '!/^#/ && NF && $1 != d' "$SYNC_BASE_FILE" 2>/dev/null || true
      echo "${local_dir} ${sha}"
    } | LC_ALL=C sort
  } > "$tmp"
  cat "$tmp" > "$SYNC_BASE_FILE"
  rm -f "$tmp"
  git add "$SYNC_BASE_FILE"
}

# ---------------------------------------------------------------------------
# Helper: copy the execute bit from $upstream_file to $target_file.
# git archive preserves the mode from the tree object, so $upstream_file
# already has the correct 755/644 mode after tar extraction.
# ---------------------------------------------------------------------------
sync_mode() {
  local upstream_file="$1" target_file="$2"
  if [[ -x "$upstream_file" ]]; then
    chmod +x "$target_file"
  else
    chmod -x "$target_file"
  fi
}

# ---------------------------------------------------------------------------
# Helper: sync a subdirectory from upstream, file-by-file.
#   - New file from upstream  - add it
#   - Header-only diff        - apply header-merge (keep our header, take upstream body)
#   - Functional diff         - attempt 3-way merge; add to MANUAL_REVIEW list on conflict
#   - Our file, not upstream  - keep as-is (our intentional addition)
# Usage: sync_subdir <upstream_dir> <local_dir> <subdir_name>
# Reads: global SYNC_BASE (upstream commit used as the 3-way merge ancestor).
# Sets: appends to global MANUAL_REVIEW array on functional conflicts.
# ---------------------------------------------------------------------------
sync_subdir() {
  local upstream_dir="$1" local_dir="$2" subdir="$3"

  if ! git rev-parse "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/${subdir}" &>/dev/null; then
    return 0
  fi

  echo "   Processing ${subdir}/..."

  # Extract all upstream files for this subdir into a temp dir
  local strip
  strip=$(( $(echo "${upstream_dir}" | tr -cd '/' | wc -c) + 1 ))
  local tmpd
  tmpd=$(mktemp -d)
  if ! git archive "remotes/${BITNAMI_REMOTE}/main" "${upstream_dir}/${subdir}/" \
    | tar -x --strip-components="${strip}" -C "${tmpd}"; then
    MANUAL_REVIEW+=("${local_dir}/${subdir}/")
    echo "     ! failed to extract upstream ${subdir}/; kept ours (manual review needed)"
    rm -rf "$tmpd"
    return 0
  fi

  # Walk every file upstream provides
  while IFS= read -r upstream_file; do
    local rel="${upstream_file#${tmpd}/}"   # relative path within subdir tree
    local our_file="${local_dir}/${rel}"

    if [[ ! -f "$our_file" ]]; then
      # New file from upstream - add it
      mkdir -p "$(dirname "$our_file")"
      cp "$upstream_file" "$our_file"
      git add "$our_file"
      echo "     + added: $rel"
      continue
    fi

    if diff -q "$upstream_file" "$our_file" >/dev/null 2>&1; then
      continue  # identical, nothing to do
    fi

    # Files differ - check if it's header-only or functional.
    # If a file cannot be processed by the Python helper (e.g. unexpected encoding),
    # keep ours and mark it for manual review instead of aborting the whole sync run.
    if ! our_functional=$(python3 -c "$STRIP_HEADER_PY" "$our_file" 2>/dev/null); then
      MANUAL_REVIEW+=("${local_dir}/${rel}")
      echo "     ! strip-header failed; kept ours (manual review needed): $rel"
      continue
    fi
    if ! upstream_functional=$(python3 -c "$STRIP_HEADER_PY" "$upstream_file" 2>/dev/null); then
      MANUAL_REVIEW+=("${local_dir}/${rel}")
      echo "     ! strip-header failed for upstream; kept ours (manual review needed): $rel"
      continue
    fi

    if [[ "$our_functional" == "$upstream_functional" ]]; then
      # Only header differs (branding, copyright) - apply header-merge
      if ! python3 -c "$MERGE_FILE_PY" "$our_file" "$upstream_file" "script" > "${our_file}.merged" 2>/dev/null; then
        MANUAL_REVIEW+=("${local_dir}/${rel}")
        echo "     ! header-merge failed; kept ours (manual review needed): $rel"
        rm -f "${our_file}.merged"
        continue
      fi
      mv "${our_file}.merged" "$our_file"
      sync_mode "$upstream_file" "$our_file"
      git add "$our_file"
      echo "     ~ header-merged: $rel"
    else
      # Functional difference - attempt 3-way merge against the last synced upstream version.
      # If no ancestor is available or merge has conflicts, keep ours and flag for review.
      local ancestor_tmp ancestor_stripped_f
      ancestor_tmp=$(mktemp)
      ancestor_stripped_f=$(mktemp)

      if [[ -n "$SYNC_BASE" ]]; then
        git show "${SYNC_BASE}:${upstream_dir}/${rel}" > "$ancestor_tmp" 2>/dev/null || true
      fi
      if [[ -s "$ancestor_tmp" ]]; then
        if ! python3 -c "$STRIP_HEADER_PY" "$ancestor_tmp" > "$ancestor_stripped_f" 2>/dev/null; then
          MANUAL_REVIEW+=("${local_dir}/${rel}")
          echo "     ! strip-header failed for ancestor; kept ours (manual review needed): $rel"
          rm -f "$ancestor_tmp" "$ancestor_stripped_f"
          continue
        fi
      fi

      if [[ -s "$ancestor_stripped_f" ]]; then
        local our_stripped_f upstream_stripped_f merge_tmp merge_rc
        our_stripped_f=$(mktemp)
        upstream_stripped_f=$(mktemp)
        merge_tmp=$(mktemp)
        merge_rc=0

        if ! python3 -c "$STRIP_HEADER_PY" "$our_file" > "$our_stripped_f" 2>/dev/null; then
          MANUAL_REVIEW+=("${local_dir}/${rel}")
          echo "     ! strip-header failed during 3-way prep; kept ours (manual review needed): $rel"
          rm -f "$our_stripped_f" "$upstream_stripped_f" "$merge_tmp" "$ancestor_tmp" "$ancestor_stripped_f"
          continue
        fi
        if ! python3 -c "$STRIP_HEADER_PY" "$upstream_file" > "$upstream_stripped_f" 2>/dev/null; then
          MANUAL_REVIEW+=("${local_dir}/${rel}")
          echo "     ! strip-header failed for upstream during 3-way prep; kept ours (manual review needed): $rel"
          rm -f "$our_stripped_f" "$upstream_stripped_f" "$merge_tmp" "$ancestor_tmp" "$ancestor_stripped_f"
          continue
        fi
        cp "$our_stripped_f" "$merge_tmp"

        git merge-file --quiet \
          "$merge_tmp" "$ancestor_stripped_f" "$upstream_stripped_f" \
          2>/dev/null || merge_rc=$?

        if [[ $merge_rc -eq 0 ]]; then
          # Clean 3-way merge - prepend our header to the merged body
          if ! python3 -c "$EXTRACT_HEADER_PY" "$our_file" \
            | cat - "$merge_tmp" > "${our_file}.merged"; then
            MANUAL_REVIEW+=("${local_dir}/${rel}")
            echo "     ! failed to rebuild merged file; kept ours (manual review needed): $rel"
            rm -f "${our_file}.merged"
            rm -f "$our_stripped_f" "$upstream_stripped_f" "$merge_tmp" "$ancestor_tmp" "$ancestor_stripped_f"
            continue
          fi

          # For libbitnami.sh, always preserve our custom welcome-page function.
          if [[ "$(basename "$rel")" == "libbitnami.sh" ]]; then
            if ! python3 -c "$PATCH_WELCOME_FUNCTION_PY" "$our_file" "${our_file}.merged" \
              > "${our_file}.patched" 2>/dev/null; then
              MANUAL_REVIEW+=("${local_dir}/${rel}")
              echo "     ! failed to preserve custom welcome function; kept ours (manual review needed): $rel"
              rm -f "${our_file}.merged" "${our_file}.patched"
              rm -f "$our_stripped_f" "$upstream_stripped_f" "$merge_tmp" "$ancestor_tmp" "$ancestor_stripped_f"
              continue
            fi
            mv "${our_file}.patched" "${our_file}.merged"
          fi

          mv "${our_file}.merged" "$our_file"
          sync_mode "$upstream_file" "$our_file"
          git add "$our_file"
          echo "     ~ auto-merged (3-way): $rel"
        else
          # Conflicts: for libbitnami.sh try upstream merge + preserve welcome
          # function; otherwise keep ours and flag for review.
          if [[ "$(basename "$rel")" == "libbitnami.sh" ]]; then
            local result_tmp
            result_tmp=$(mktemp)
            if python3 -c "$MERGE_FILE_PY" "$our_file" "$upstream_file" "script" > "$result_tmp" 2>/dev/null \
              && python3 -c "$PATCH_WELCOME_FUNCTION_PY" "$our_file" "$result_tmp" > "${result_tmp}.patched" 2>/dev/null; then
              mv "${result_tmp}.patched" "$our_file"
              sync_mode "$upstream_file" "$our_file"
              git add "$our_file"
              echo "     ~ conflict fallback merged upstream and preserved welcome function: $rel"
            else
              MANUAL_REVIEW+=("${local_dir}/${rel}")
              echo "     ! merge conflict; kept ours (review needed): $rel"
            fi
            rm -f "$result_tmp" "${result_tmp}.patched"
          else
            MANUAL_REVIEW+=("${local_dir}/${rel}")
            echo "     ! merge conflict; kept ours (review needed): $rel"
          fi
        fi

        rm -f "$our_stripped_f" "$upstream_stripped_f" "$merge_tmp"
      else
        # No ancestor: sync base not recorded, or the file did not exist upstream then.
        if [[ "$(basename "$rel")" == "libbitnami.sh" ]]; then
          local result_tmp
          result_tmp=$(mktemp)
          if python3 -c "$MERGE_FILE_PY" "$our_file" "$upstream_file" "script" > "$result_tmp" 2>/dev/null \
            && python3 -c "$PATCH_WELCOME_FUNCTION_PY" "$our_file" "$result_tmp" > "${result_tmp}.patched" 2>/dev/null; then
            mv "${result_tmp}.patched" "$our_file"
            sync_mode "$upstream_file" "$our_file"
            git add "$our_file"
            echo "     ~ no ancestor fallback merged upstream and preserved welcome function: $rel"
          else
            MANUAL_REVIEW+=("${local_dir}/${rel}")
            echo "     ! no ancestor; kept ours (manual review needed): $rel"
            echo "       upstream diff: git diff remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/${rel} -- ${our_file}"
          fi
          rm -f "$result_tmp" "${result_tmp}.patched"
        else
          MANUAL_REVIEW+=("${local_dir}/${rel}")
          echo "     ! no ancestor; kept ours (manual review needed): $rel"
          echo "       upstream diff: git diff remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/${rel} -- ${our_file}"
        fi
      fi

      rm -f "$ancestor_tmp" "$ancestor_stripped_f"
    fi
  done < <(find "$tmpd" -type f | sort)

  # Files we have locally that don't exist upstream are kept as-is (intentional additions),
  # EXCEPT for the checksums directory: those are fully upstream-owned (no local additions).
  # Remove any .sha256 files we have that are not in the upstream snapshot (tmpd).
  # NOTE: tmpd stores files as "${subdir}/opt/bitnami/checksums/..." so sha_rel must be
  # looked up as "${tmpd}/${subdir}/${sha_rel}" (subdir = e.g. "prebuildfs").
  #
  # IMPORTANT: only prune when upstream STILL HAS a checksums directory.  If upstream
  # removed the directory entirely (a structural change — bitnami dropped checksums from
  # their repo), our files are treated as intentional local additions and kept as-is.
  local cs_dir="${local_dir}/${subdir}/opt/bitnami/checksums"
  local upstream_cs_dir="${tmpd}/${subdir}/opt/bitnami/checksums"
  if [[ -d "$cs_dir" && -d "$upstream_cs_dir" ]]; then
    while IFS= read -r local_sha; do
      local sha_rel="${local_sha#${local_dir}/${subdir}/}"
      if [[ ! -f "${tmpd}/${subdir}/${sha_rel}" ]]; then
        git rm -f "$local_sha" 2>/dev/null || true
        echo "     - removed stale checksum: ${sha_rel}"
      fi
    done < <(find "$cs_dir" -name '*.sha256' | sort)
  fi

  rm -rf "$tmpd"
  git add "${local_dir}/${subdir}/" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Helper: sync ALL subdirectories of an image dir from upstream (generic).
# Discovers which subdirs exist in upstream and calls sync_subdir for each.
# Also handles subdirs we have locally that upstream doesn't (kept as-is).
# ---------------------------------------------------------------------------
sync_all_subdirs() {
  local upstream_dir="$1" local_dir="$2"

  # Collect subdirs that exist in upstream for this image path
  local upstream_subdirs
  upstream_subdirs=$(git ls-tree --name-only "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}" 2>/dev/null \
    | while IFS= read -r entry; do
        # Only include entries that are trees (directories), skip files
        if git rev-parse "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/${entry}" &>/dev/null; then
          obj_type=$(git cat-file -t "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/${entry}" 2>/dev/null || echo 'blob')
          [[ "$obj_type" == 'tree' ]] && echo "$entry"
        fi
      done)

  while IFS= read -r subdir; do
    [[ -z "$subdir" ]] && continue
    sync_subdir "$upstream_dir" "$local_dir" "$subdir"
  done <<< "$upstream_subdirs"
}

# ---------------------------------------------------------------------------
# Setup remote
# ---------------------------------------------------------------------------
if ! git remote | grep -q "^${BITNAMI_REMOTE}$"; then
  echo "Adding '${BITNAMI_REMOTE}' remote - ${BITNAMI_REPO}"
  git remote add "${BITNAMI_REMOTE}" "${BITNAMI_REPO}"
fi

# Skip fetch if the remote ref already exists (e.g. the CI workflow pre-fetched it).
# Fetching multiple times at different depths corrupts git's shallow file.
if ! git rev-parse "remotes/${BITNAMI_REMOTE}/main" &>/dev/null 2>&1; then
  echo "Fetching ${BITNAMI_REMOTE}/main..."
  # Deep enough to normally contain every recorded sync base; older ones are fetched on demand.
  git fetch "${BITNAMI_REMOTE}" main --depth=10000 --quiet
else
  echo "Using existing ${BITNAMI_REMOTE}/main"
fi
echo ""

# ---------------------------------------------------------------------------
# Compare each local image against upstream
# ---------------------------------------------------------------------------
CHANGED=()

echo "=== Upstream comparison ==="
while IFS= read -r local_dir; do
  upstream_dir=$(upstream_of "$local_dir")

  # Skip if upstream doesn't have this path at all
  if ! git rev-parse "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/Dockerfile" &>/dev/null; then
    printf "  %-60s [SKIP - not in upstream]\n" "${local_dir}"
    continue
  fi

  # Compare functional content (strip custom labels + header so our differences
  # don't cause false positives)
  upstream_functional=$(
    git show "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/Dockerfile" \
      | grep -v 'image\.description\|image\.documentation\|image\.source\|image\.vendor' \
      | awk '/^FROM /{found=1} found{print}'
  )
  our_functional=$(
    grep -v 'image\.description\|image\.documentation\|image\.source\|image\.vendor' \
      "${local_dir}/Dockerfile" \
      | awk '/^FROM /{found=1} found{print}'
  )

  if [[ "$upstream_functional" == "$our_functional" ]]; then
    our_ver=$(grep -m1 'org.opencontainers.image.version' "${local_dir}/Dockerfile" \
      | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)
    printf "  %-60s [up to date (%s)]\n" "${local_dir}" "${our_ver}"
  else
    upstream_ver=$(git show "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/Dockerfile" \
      | grep -m1 'org.opencontainers.image.version' | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)
    our_ver=$(grep -m1 'org.opencontainers.image.version' "${local_dir}/Dockerfile" \
      | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)

    if [[ "$upstream_ver" != "$our_ver" ]]; then
      printf "  %-60s [VERSION %s -> %s]\n" "${local_dir}" "${our_ver}" "${upstream_ver}"
    else
      printf "  %-60s [CONTENT CHANGED (%s)]\n" "${local_dir}" "${our_ver}"
    fi
    # Emit a grep-able marker used by the GitHub Actions sync workflow
    echo "${local_dir} [CHANGED]"
    CHANGED+=("$local_dir")
  fi
done < <(discover_local_dirs)

echo ""

if [[ ${#CHANGED[@]} -eq 0 ]]; then
  echo "All images are up to date with upstream."
  exit 0
fi

if [[ "$MODE" != "apply" ]]; then
  echo "---"
  echo "Run '$0 apply' to auto-merge all changes into a new branch."
  echo "---"
  exit 0
fi

# ---------------------------------------------------------------------------
# Apply mode: create branch + fully auto-merge every changed image
# ---------------------------------------------------------------------------
BRANCH="sync/upstream-$(date +%Y%m%d)"
git rev-parse --verify "$BRANCH" &>/dev/null && BRANCH="${BRANCH}-$(date +%H%M)"

echo "Creating branch: ${BRANCH}"
git checkout -b "$BRANCH"
echo ""

MANUAL_REVIEW=()
UPSTREAM_HEAD=$(git rev-parse "remotes/${BITNAMI_REMOTE}/main")

for local_dir in "${CHANGED[@]}"; do
  upstream_dir=$(upstream_of "$local_dir")

  # Upstream may delete/move a path between sync runs; skip safely in apply mode.
  if ! git rev-parse "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/Dockerfile" &>/dev/null; then
    echo "[sync] ${local_dir}"
    echo "   ! upstream Dockerfile missing; skipping"
    echo ""
    continue
  fi

  echo "[sync] ${local_dir}"
  SYNC_BASE=$(sync_base_of "$local_dir")

  # -- Dockerfile: 3-way merge with the last synced upstream version as ancestor --
  # Keeps our header + selected OCI labels while still preserving our functional
  # additions. If no ancestor or merge conflicts occur, fall back to upstream body.
  echo "   Merging Dockerfile..."
  upstream_df=$(mktemp)
  ancestor_df=$(mktemp)
  our_stripped_df=$(mktemp)
  upstream_stripped_df=$(mktemp)
  ancestor_stripped_df=$(mktemp)
  merge_df=$(mktemp)
  result_df=$(mktemp)
  norm_tmp=$(mktemp)
  git show "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/Dockerfile" > "$upstream_df"

  if [[ -n "$SYNC_BASE" ]]; then
    git show "${SYNC_BASE}:${upstream_dir}/Dockerfile" > "$ancestor_df" 2>/dev/null || true
  fi

  if [[ -s "$ancestor_df" ]]; then
    python3 -c "$STRIP_HEADER_PY" "${local_dir}/Dockerfile" > "$our_stripped_df"
    python3 -c "$STRIP_HEADER_PY" "$upstream_df" > "$upstream_stripped_df"
    python3 -c "$STRIP_HEADER_PY" "$ancestor_df" > "$ancestor_stripped_df"

    # Normalize upstream-owned values before 3-way to avoid stale component pins.
    python3 -c "$NORMALIZE_VOLATILE_PY" "$our_stripped_df" "$upstream_stripped_df" > "$norm_tmp"
    mv "$norm_tmp" "$our_stripped_df"
    python3 -c "$NORMALIZE_VOLATILE_PY" "$ancestor_stripped_df" "$upstream_stripped_df" > "$norm_tmp"
    mv "$norm_tmp" "$ancestor_stripped_df"

    cp "$our_stripped_df" "$merge_df"
    df_merge_rc=0
    git merge-file --quiet "$merge_df" "$ancestor_stripped_df" "$upstream_stripped_df" \
      2>/dev/null || df_merge_rc=$?

    if [[ $df_merge_rc -eq 0 ]]; then
      python3 -c "$EXTRACT_HEADER_PY" "${local_dir}/Dockerfile" > "$result_df"
      cat "$merge_df" >> "$result_df"
      if python3 -c "$PATCH_COMPONENTS_FROM_UPSTREAM_PY" "$upstream_df" "$result_df" > "${result_df}.components" 2>/dev/null; then
        mv "${result_df}.components" "$result_df"
      else
        rm -f "${result_df}.components"
        echo "     ! components patch failed; keeping merged COMPONENTS block"
      fi
      python3 -c "$PATCH_LABELS_PY" "${local_dir}/Dockerfile" "$result_df" > "${result_df}.patched"
      mv "${result_df}.patched" "${local_dir}/Dockerfile"
      echo "     ~ auto-merged (3-way): Dockerfile"
    else
      python3 -c "$MERGE_FILE_PY" "${local_dir}/Dockerfile" "$upstream_df" "dockerfile" > "$result_df"
      mv "$result_df" "${local_dir}/Dockerfile"
      MANUAL_REVIEW+=("${local_dir}/Dockerfile")
      echo "     ! merge conflict; took upstream body (review needed): Dockerfile"
    fi
  else
    python3 -c "$MERGE_FILE_PY" "${local_dir}/Dockerfile" "$upstream_df" "dockerfile" > "$result_df"
    mv "$result_df" "${local_dir}/Dockerfile"
    MANUAL_REVIEW+=("${local_dir}/Dockerfile")
    echo "     ! no ancestor; took upstream Dockerfile body (manual review needed): Dockerfile"
  fi

  rm -f "$upstream_df" "$ancestor_df" "$our_stripped_df" "$upstream_stripped_df" "$ancestor_stripped_df" "$merge_df" "$result_df" "$norm_tmp"
  git add "${local_dir}/Dockerfile"

  # -- all subdirectories (file-by-file, preserving our functional changes) ---
  sync_all_subdirs "$upstream_dir" "$local_dir"

  # -- docker-compose.yml: sync from upstream, always preserve soldevelo image ref ---
  local_image_name=$(echo "$local_dir" | cut -d/ -f2)
  if git rev-parse "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/docker-compose.yml" &>/dev/null; then
    echo "   Processing docker-compose.yml..."
    upstream_compose=$(mktemp)
    git show "remotes/${BITNAMI_REMOTE}/main:${upstream_dir}/docker-compose.yml" > "$upstream_compose"
    patched_compose=$(mktemp)
    python3 -c "$PATCH_COMPOSE_IMAGE_PY" "$upstream_compose" "$local_image_name" "${local_dir}/docker-compose.yml" > "$patched_compose"
    if [[ ! -f "${local_dir}/docker-compose.yml" ]]; then
      cp "$patched_compose" "${local_dir}/docker-compose.yml"
      git add "${local_dir}/docker-compose.yml"
      echo "     + added: docker-compose.yml (soldevelo image ref applied)"
    elif ! diff -q "$patched_compose" "${local_dir}/docker-compose.yml" >/dev/null 2>&1; then
      cp "$patched_compose" "${local_dir}/docker-compose.yml"
      git add "${local_dir}/docker-compose.yml"
      echo "     ~ updated: docker-compose.yml (upstream changes + soldevelo image ref preserved)"
    fi
    rm -f "$upstream_compose" "$patched_compose"
  fi

  # If nothing changed for this image after merge steps, skip tags-info update.
  # The recorded sync base stays too: an older ancestor is still a correct one.
  if git diff --quiet -- "$local_dir" && git diff --cached --quiet -- "$local_dir"; then
    echo "   No effective changes detected; skipping tags-info.yaml"
    echo ""
    continue
  fi

  # -- tags-info.yaml ------------------------------------------------------
  TAGS_FILE="${local_dir}/tags-info.yaml"
  if [[ -f "$TAGS_FILE" ]]; then
    NEW_VER=$(grep -m1 'APP_VERSION=' "${local_dir}/Dockerfile" \
      | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)
    if [[ -z "$NEW_VER" ]]; then
      NEW_VER=$(grep -m1 'org.opencontainers.image.version' "${local_dir}/Dockerfile" \
        | grep -oE '[0-9]+(\.[0-9]+)*' | head -1)
    fi
    # Some images (e.g. os-shell) intentionally use non-patch tags like "12"
    # and have no X.Y.Z in tags-info.yaml. Do not fail on missing semver.
    OLD_VER=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' "$TAGS_FILE" | head -1 || true)
    if [[ -z "$OLD_VER" || "$OLD_VER" == "$NEW_VER" ]]; then
      echo "   Bumping revision in tags-info.yaml (version unchanged at ${NEW_VER})"
      python3 -c "$BUMP_REVISION_PY" "$TAGS_FILE"
    else
      echo "   Updating tags-info.yaml -> version ${NEW_VER}, revision 0"
      python3 -c "$UPDATE_TAGS_PY" "$TAGS_FILE" "$NEW_VER"
    fi
    git add "$TAGS_FILE"
  fi

  record_sync_base "$local_dir" "$UPSTREAM_HEAD"

  echo ""
done

# Some images always differ from upstream because of our intentional changes, so
# there may be nothing to commit. That is only a clean result when no file needs
# review: a conflict kept at our version leaves no diff either.
if git diff --cached --quiet; then
  git checkout --quiet -
  git branch --quiet -d "$BRANCH"
  if [[ ${#MANUAL_REVIEW[@]} -eq 0 ]]; then
    echo "Nothing to sync: the remaining differences are our own changes."
    exit 0
  fi
  echo "ERROR: nothing was merged, but these files conflict with upstream and need manual review:" >&2
  for f in "${MANUAL_REVIEW[@]}"; do
    echo "[REVIEW] $f" >&2
  done
  exit 1
fi

git commit -m "chore: sync upstream bitnami changes"

echo "Sync complete. Branch: ${BRANCH}"
echo "Diff vs main:  git diff main"
echo "Push:          git push -u origin ${BRANCH}"
echo "Then open a PR - merging it will trigger the build-and-publish workflow."

if [[ ${#MANUAL_REVIEW[@]} -gt 0 ]]; then
  echo ""
  echo "WARNING: Files where 3-way merge had conflicts (kept our version; needs manual review):"
  for f in "${MANUAL_REVIEW[@]}"; do
    echo "   $f"
    # Machine-readable marker parsed by the GitHub Actions sync workflow
    echo "[REVIEW] $f"
  done
  echo ""
  echo "   For each file above, compare our version with the current upstream:"
  echo "   upstream path: replace 'soldevelo/' with 'bitnami/' in the path above"
  echo "   git diff \"remotes/bitnami/main:<upstream_path>\" -- <our_path>"
fi

git status --short
