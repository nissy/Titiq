#!/usr/bin/env python3
"""Builds the merge-ut dictionary from pinned sources.

    import_merge_ut.py [--profile sample|safe|daily|rich|max]
                       [--sample-lines N] [--bash-path PATH]

Checks out the pinned merge-ut-dictionaries revision into a throwaway folder
under dist/dictionary/merge-ut/, applies Mozcot's patch, runs its make.sh
against Mozcot's own base dictionary and puts the result, a sample of its
first lines and a manifest into src/data/dictionary_koyasi/generated/. A
dictionary generated earlier is replaced only after the new one passed every
check.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import uuid

import dictionary_common as common

common.ensure_python()

import pin_dictionary_inputs as pins  # noqa: E402

# The upstream source that local builds and GitHub Actions both use. After
# changing this revision, validate the managed patch again.
UPSTREAM_REVISION = "640844881690e877d0e54dff024edb8ec7b77290"
EXPECTED_MERGE_SCRIPT_BLOB = "778e4620117aa0eda85f7572a40413e2783cef9a"
UPSTREAM_URL = "https://github.com/utuhiro78/merge-ut-dictionaries.git"

WORK_ROOT = common.REPO_ROOT / "dist" / "dictionary" / "merge-ut"
PATCH = common.DICTIONARY_TOOLS / "patches" / "merge_ut_mozcot_local.patch"
CONTRACT_TEST = common.DICTIONARY_TOOLS / "tests" / "test_merge_ut_patch.py"
DICTIONARY_OSS_DIR = common.REPO_ROOT / "src" / "data" / "dictionary_oss"
MANIFEST = common.GENERATED_DIR / "merge-ut-source.json"

REQUIRED_SHELL_TOOLS = ("rm", "mv", "cat", "bzip2", "git")
IS_WINDOWS = os.name == "nt"

# The dictionaries that make.sh merges, by profile. Every other flag of
# make.sh, generate_latest included, is switched off.
MAKE_FLAGS = (
    "alt_cannadic", "edict2", "jawiki", "neologd", "personal_names",
    "place_names", "skk_jisyo", "sudachidict", "generate_latest",
)
PROFILE_DICTIONARIES = {
    # Minimal and reproducible first profile.
    "sample": {"place_names", "sudachidict"},
    # Current daily baseline. Keep this conservative until there is cost
    # profiling.
    "daily": {"place_names", "sudachidict"},
    # Broad recall, but not the full legacy and GPL-heavy set.
    "rich": {"jawiki", "neologd", "personal_names", "place_names",
             "sudachidict"},
    # Experimental full recall.
    "max": {"alt_cannadic", "edict2", "jawiki", "neologd", "personal_names",
            "place_names", "skk_jisyo", "sudachidict"},
}


def _git(*arguments: str, cwd: Path | None = None) -> str:
    """Runs git and returns what it printed, without the line end."""
    command = ["git"]
    if cwd is not None:
        command += ["-C", str(cwd)]
    command += arguments
    try:
        result = subprocess.run(
            command, check=True, stdout=subprocess.PIPE, text=True)
    except subprocess.CalledProcessError as error:
        raise common.DictionaryError(
            f"git {' '.join(arguments[:2])} failed with exit code "
            f"{error.returncode}.") from error
    return result.stdout.strip()


# --- Bash ------------------------------------------------------------------

def bash_tools_directory(bash: Path) -> Path:
    """Returns the folder of the shell tools that belong to `bash`.

    A Bash executable alone is not a complete POSIX build environment: on
    Windows the tools are in the usr/bin of the same MSYS2 or Git for Windows.
    """
    directory = bash.parent
    if not IS_WINDOWS:
        return directory
    parent = directory.parent
    if directory.name.lower() == "bin" and parent.name.lower() == "usr":
        return directory
    sibling = parent / "usr" / "bin"
    return sibling if sibling.is_dir() else directory


def bash_environment(bash: Path) -> dict[str, str]:
    """Returns the environment to run `bash` in."""
    environment = dict(os.environ)
    if IS_WINDOWS:
        # This must be the usr/bin of the SAME MSYS or Git Bash runtime.
        environment["PATH"] = (
            f"{bash_tools_directory(bash)}{os.pathsep}"
            f"{environment.get('PATH', '')}")
    return environment


def _has_toolchain(bash: Path) -> bool:
    if not bash.is_file():
        return False
    # No login shell: profile startup files may replace the inherited PATH.
    probe = ("for utility in %s; do command -v \"$utility\" >/dev/null 2>&1 "
             "|| exit 22; done" % " ".join(REQUIRED_SHELL_TOOLS))
    try:
        return subprocess.call(
            [str(bash), "--noprofile", "--norc", "-c", probe],
            env=bash_environment(bash),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0
    except OSError:
        return False


def _windows_bash_candidates() -> list[Path]:
    candidates = [
        common.REPO_ROOT / "src/third_party/msys64/usr/bin/bash.exe",
        common.REPO_ROOT / "src/third_party/msys64/bin/bash.exe",
        Path(r"C:\Program Files\Git\bin\bash.exe"),
        Path(r"C:\Program Files\Git\usr\bin\bash.exe"),
        Path(r"C:\Program Files (x86)\Git\bin\bash.exe"),
        Path(r"C:\Program Files (x86)\Git\usr\bin\bash.exe"),
    ]
    # The WSL launchers are not the MSYS or Git Bash that make.sh needs: they
    # depend on the default WSL distribution.
    wsl_launchers = set()
    for variable, tail in (("WINDIR", "System32"),
                           ("LOCALAPPDATA", r"Microsoft\WindowsApps")):
        if os.environ.get(variable):
            wsl_launchers.add(
                os.path.normcase(
                    os.path.join(os.environ[variable], tail, "bash.exe")))
    for directory in os.environ.get("PATH", "").split(os.pathsep):
        candidate = Path(directory) / "bash.exe"
        if os.path.normcase(str(candidate)) not in wsl_launchers:
            candidates.append(candidate)
    return candidates


def find_bash(requested: str = "") -> Path:
    """Returns a Bash that has every tool make.sh needs."""
    tools = ", ".join(REQUIRED_SHELL_TOOLS)
    if requested:
        if _has_toolchain(Path(requested)):
            return Path(requested).resolve()
        raise common.DictionaryError(
            f"Specified bash lacks required tools ({tools}): {requested}")
    if IS_WINDOWS:
        candidates = _windows_bash_candidates()
    else:
        on_path = shutil.which("bash")
        candidates = [Path(on_path)] if on_path else []
        candidates += [Path("/bin/bash"), Path("/usr/bin/bash")]
    for candidate in candidates:
        if _has_toolchain(candidate):
            return candidate.resolve() if IS_WINDOWS else candidate
    hint = " Check MSYS2 or Git for Windows usr\\bin." if IS_WINDOWS else ""
    raise common.DictionaryError(
        f"No complete Bash toolchain found (requires {tools}).{hint}")


# --- make.sh ---------------------------------------------------------------

def set_make_flag(content: str, name: str, enabled: bool) -> str:
    """Switches one `name="true"` line of make.sh on or off."""
    line = f'{name}="true"'
    pattern = re.compile(r"(?m)^#?" + re.escape(line) + r"(?=\r?$)")
    found = len(pattern.findall(content))
    if found != 1:
        raise common.DictionaryError(
            f"Expected one make.sh flag '{name}', found {found}. Upstream "
            "layout changed.")
    return pattern.sub(line if enabled else "#" + line, content)


def patch_make(content: str, profile: str) -> str:
    """Returns make.sh for `profile`: its dictionaries only, stopping at the
    first failure and running the Python in $MOZCOT_PYTHON."""
    enabled = PROFILE_DICTIONARIES[profile]
    for name in MAKE_FLAGS:
        content = set_make_flag(content, name, name in enabled)

    # Upstream make.sh does not stop reliably on failures, such as a missing
    # bzip2.
    first_newline = content.find("\n")
    if first_newline < 0 or not content.startswith("#!"):
        raise common.DictionaryError(
            "Unexpected make.sh header; cannot enable fail-fast safely.")
    content = (content[:first_newline + 1] + "set -eo pipefail\n" +
               content[first_newline + 1:])

    # make.sh runs a bare `python`, which macOS does not have.
    pattern = re.compile(
        r"(?m)^python (?=merge_dictionaries\.py mozcdic-ut\.txt\r?$)")
    found = len(pattern.findall(content))
    if found != 1:
        raise common.DictionaryError(
            f"Expected one make.sh python command, found {found}. Upstream "
            "layout changed.")
    return pattern.sub('"$MOZCOT_PYTHON" ', content)


# --- The throwaway checkout ------------------------------------------------

def check_out_upstream(merge_repo: Path) -> Path:
    """Checks out the pinned merge-ut revision with Mozcot's patch applied
    and returns its merge_dictionaries.py."""
    merge_repo.parent.mkdir(parents=True, exist_ok=True)
    _git("-c", "core.autocrlf=false", "init", "-q", str(merge_repo))
    _git("remote", "add", "origin", UPSTREAM_URL, cwd=merge_repo)
    _git("-c", "core.autocrlf=false", "fetch", "--depth", "1", "origin",
         UPSTREAM_REVISION, cwd=merge_repo)
    _git("-c", "core.autocrlf=false", "checkout", "-q", "--detach",
         "FETCH_HEAD", cwd=merge_repo)
    revision = _git("rev-parse", "HEAD", cwd=merge_repo)
    if revision != UPSTREAM_REVISION:
        raise common.DictionaryError(
            f"Upstream revision mismatch: {revision}")

    merge_script = merge_repo / "src" / "merge" / "merge_dictionaries.py"
    blob = _git("hash-object", "--", str(merge_script), cwd=merge_repo)
    if blob != EXPECTED_MERGE_SCRIPT_BLOB:
        raise common.DictionaryError(
            f"Upstream merge_dictionaries.py changed: {blob}. Review patch "
            "before continuing.")

    _git("apply", "--unidiff-zero", "--check", str(PATCH), cwd=merge_repo)
    _git("apply", "--unidiff-zero", str(PATCH), cwd=merge_repo)
    print("Managed merge_dictionaries.py patch applied: PASS")

    if subprocess.call([sys.executable, str(CONTRACT_TEST), "--script",
                        str(merge_script)]) != 0:
        raise common.DictionaryError(
            "Patched merge_dictionaries.py contract test failed.")
    print("Mozcot dictionary patch contract: PASS")
    return merge_script


def _remove_tree(path: Path) -> None:
    def make_writable(function, target, _error):
        # Git marks its object files read-only, which stops Windows from
        # deleting them.
        os.chmod(target, stat.S_IWRITE)
        function(target)
    shutil.rmtree(path, onexc=make_writable)


# --- The generated files ---------------------------------------------------

def output_files(profile: str) -> tuple[Path, Path]:
    """Returns the paths of the full dictionary and of its sample."""
    if profile == "sample":
        # The file names that the later steps have always read.
        return (common.GENERATED_DIR / "mozcdic-ut-safe.txt",
                common.GENERATED_DIR / "mozcdic-ut-sample.txt")
    return (common.GENERATED_DIR / f"mozcdic-ut-{profile}.txt",
            common.GENERATED_DIR / f"mozcdic-ut-{profile}-sample.txt")


def check_generated(generated: Path) -> tuple[int, int]:
    """Checks what make.sh wrote and returns its size and line count.

    A failing `cat ... > mozcdic-ut.txt` leaves an empty file behind.
    """
    if not generated.is_file():
        raise common.DictionaryError("mozcdic-ut.txt was not generated.")
    size = generated.stat().st_size
    if size <= 0:
        raise common.DictionaryError(
            "Generated dictionary is empty; existing output left intact: "
            f"{generated}")
    lines = common.count_lines(generated)
    if lines <= 0:
        raise common.DictionaryError(
            "Generated dictionary has no entries; existing output left "
            f"intact: {generated}")
    if len(common.read_head(generated, 1)[0].split("\t")) != 5:
        raise common.DictionaryError(
            "Generated dictionary has invalid first entry; existing output "
            f"left intact: {generated}")
    return size, lines


def install_generated(generated: Path, size: int, out_file: Path,
                      sample_file: Path, sample_lines: int) -> None:
    """Puts the dictionary and its sample in place, both or neither."""
    staged_full = common.temporary_sibling(out_file)
    staged_sample = None
    try:
        shutil.copyfile(generated, staged_full)
        if staged_full.stat().st_size != size:
            raise common.DictionaryError("Staged dictionary size mismatch.")
        if sample_lines > 0:
            sample = common.read_head(staged_full, sample_lines)
            if not sample:
                raise common.DictionaryError(
                    "Generated sample dictionary would be empty.")
            staged_sample = common.temporary_sibling(sample_file)
            staged_sample.write_bytes(
                "".join(line + "\n" for line in sample).encode("utf-8"))
            if staged_sample.stat().st_size <= 0:
                raise common.DictionaryError(
                    "Staged sample dictionary is empty.")
        os.replace(staged_full, out_file)
        if staged_sample:
            os.replace(staged_sample, sample_file)
    finally:
        staged_full.unlink(missing_ok=True)
        if staged_sample:
            staged_sample.unlink(missing_ok=True)


def _report(title: str, path: Path, lines: int, size: int) -> None:
    print("")
    print(title)
    print(f"  {path}")
    print("Lines:")
    print(f"  {lines}")
    print("Bytes:")
    print(f"  {size}")


def import_merge_ut(profile: str = "sample", sample_lines: int = 5000,
                    bash_path: str = "") -> None:
    for required in (common.LOCK_FILE, PATCH):
        if not required.is_file():
            raise common.DictionaryError(f"Missing file: {required}")
    lock = pins.read_lock(common.LOCK_FILE)
    if lock["merge_ut"]["revision"] != UPSTREAM_REVISION:
        raise common.DictionaryError(
            "merge-ut parent revision and input lock disagree; review before "
            "running")

    profile = "sample" if profile == "safe" else profile
    run_root = WORK_ROOT / f"run-{uuid.uuid4().hex}"
    merge_repo = run_root / "merge-ut-dictionaries"
    merge_dir = merge_repo / "src" / "merge"

    print(f"Repo root: {common.REPO_ROOT}")
    print(f"Work root: {WORK_ROOT}")
    print(f"Output dir: {common.GENERATED_DIR}")
    print(f"Profile: {profile}")
    print(f"Upstream revision: {UPSTREAM_REVISION}")
    print(f"Isolated work root: {run_root}")
    WORK_ROOT.mkdir(parents=True, exist_ok=True)
    common.GENERATED_DIR.mkdir(parents=True, exist_ok=True)

    # Check the shell tools BEFORE cloning anything or replacing outputs.
    bash = find_bash(bash_path)
    print(f"Using bash: {bash}")
    print(f"Using Bash tool directory: {bash_tools_directory(bash)}")
    print(f"Required shell tools: {', '.join(REQUIRED_SHELL_TOOLS)} "
          "(preflight PASS)")
    print(f"Using Python: {sys.executable}")

    # The hash in daily_sources.json is the only acceptable identity of the
    # dated Wikipedia snapshot.
    wiki_index = pins.stage_wiki(common.REPO_ROOT, lock)
    print(f"Locked Wikipedia index: {wiki_index}")

    # A throwaway checkout: an old one can hold local patches and generated
    # files, which must not reach this run.
    merge_script = check_out_upstream(merge_repo)

    enabled = PROFILE_DICTIONARIES[profile]
    dictionaries = sorted(set(MAKE_FLAGS) - {"generate_latest"})
    print("Enabled dictionaries:")
    for name in dictionaries:
        if name in enabled:
            print(f"  + {name}")
    print("Disabled dictionaries:")
    for name in dictionaries:
        if name not in enabled:
            print(f"  - {name}")

    # Everything from here to make.sh changes ONLY the throwaway checkout.
    print(f"Patching make.sh for profile: {profile}")
    make_path = merge_dir / "make.sh"
    if not make_path.is_file():
        raise common.DictionaryError(f"make.sh was not found: {make_path}")
    make_path.write_bytes(
        patch_make(make_path.read_bytes().decode("utf-8-sig"),
                   profile).encode("utf-8"))
    # Exact Git revisions instead of moving child clones, and the pinned
    # index instead of merge-ut's lookup of the latest Wikipedia dump.
    pins.patch_staged(make_path, merge_script, lock)

    # The managed patch reads Mozcot's own dictionary, never google/mozc
    # master.
    id_def = DICTIONARY_OSS_DIR / "id.def"
    if not id_def.is_file():
        raise common.DictionaryError(
            f"Mozcot id.def is missing: {DICTIONARY_OSS_DIR}")
    base_dictionaries = sorted(
        path for path in DICTIONARY_OSS_DIR.glob("dictionary0*.txt")
        if path.is_file())
    if not base_dictionaries:
        raise common.DictionaryError(
            f"Mozcot base dictionaries not found: {DICTIONARY_OSS_DIR}")

    print("Running make.sh with Mozcot base dictionary...")
    environment = bash_environment(bash)
    environment["MOZCOT_JAWIKI_INDEX_BZ2"] = str(wiki_index)
    environment["MOZCOT_DICTIONARY_OSS_DIR"] = str(
        DICTIONARY_OSS_DIR.resolve())
    # Forward slashes, so that MSYS and Git Bash on Windows can run it too.
    environment["MOZCOT_PYTHON"] = sys.executable.replace("\\", "/")
    # No login shell, which can replace the checked PATH, and no nested bare
    # `bash`, which could be the WSL launcher.
    status = subprocess.call(
        [str(bash), "--noprofile", "--norc", "./make.sh"],
        cwd=merge_dir, env=environment)
    if status != 0:
        raise common.DictionaryError(
            f"make.sh failed with exit code {status}. Work tree retained: "
            f"{run_root}")

    # Fail before replacing existing output if a dependent source is not the
    # pinned one.
    for child in lock["merge_ut"]["children"]:
        revision = _git("rev-parse", "HEAD", cwd=merge_dir / child["name"])
        if revision != child["revision"]:
            raise common.DictionaryError(
                f"Pinned dependent revision mismatch for {child['name']}: "
                f"{revision}")

    generated = merge_dir / "mozcdic-ut.txt"
    size, lines = check_generated(generated)
    out_file, sample_file = output_files(profile)
    install_generated(generated, size, out_file, sample_file, sample_lines)

    _report("Generated full dictionary:", out_file, lines, size)
    if sample_lines > 0:
        _report("Generated sample dictionary:", sample_file,
                common.count_lines(sample_file), sample_file.stat().st_size)

    dependents = []
    for name in ("mozcdic-ut-place-names", "mozcdic-ut-sudachidict"):
        if (merge_dir / name / ".git").exists():
            dependents.append({
                "name": name,
                "revision": _git("rev-parse", "HEAD", cwd=merge_dir / name),
            })
    common.write_json(MANIFEST, {
        "upstream_repository": UPSTREAM_URL,
        "upstream_revision": UPSTREAM_REVISION,
        "upstream_merge_script_blob": EXPECTED_MERGE_SCRIPT_BLOB,
        "mozcot_patch_sha256": common.sha256_of(PATCH),
        "daily_input_lock_sha256": common.sha256_of(common.LOCK_FILE),
        "wikipedia_snapshot": lock["wikipedia"]["snapshot"],
        "wikipedia_sha256": common.sha256_of(wiki_index),
        "wikipedia_url": lock["wikipedia"]["url"],
        "dictionary_inputs": [
            {"path": path.name, "sha256": common.sha256_of(path)}
            for path in [id_def] + base_dictionaries
        ],
        "dependent_repositories": dependents,
        "output_file": out_file.name,
        "output_sha256": common.sha256_of(out_file),
        "output_lines": lines,
        "generated_at_utc": common.utc_now(),
    })
    print(f"Manifest: {MANIFEST}")

    # Only this run's checkout is deleted.
    _remove_tree(run_root)
    print(f"Isolated work tree cleaned: {run_root}")
    print("Done.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--profile", choices=["sample", "safe", "daily", "rich", "max"],
        default="sample")
    parser.add_argument("--sample-lines", type=int, default=5000)
    parser.add_argument("--bash-path", default="")
    args = parser.parse_args()
    import_merge_ut(args.profile, args.sample_lines, args.bash_path)
    return 0


if __name__ == "__main__":
    common.run_main(main)
