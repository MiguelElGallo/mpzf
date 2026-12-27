#!/usr/bin/env python3
"""Write a dbt-generated ADSO bundle into a consumer project's models directory."""

import argparse
import fcntl
import json
import os
import re
import stat
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path
from uuid import uuid4

MARKER = "MPZF_ADSO_BUNDLE "
NAME = re.compile(r"[a-z][a-z0-9_]{0,62}")
RELATIONS = ("inbound", "active", "change_log")
CHANGE_LOG_BACKUP = ".mpzf-original-change-log"


def unique_fields(pairs: list[tuple[str, object]]) -> dict[str, object]:
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate ADSO bundle field or filename")
    return fields


def read_bundle(output: str, name: str) -> dict[str, str]:
    messages = [
        line.strip()[len(MARKER) :]
        for line in output.splitlines()
        if line.strip().startswith(MARKER)
    ]
    if len(messages) != 1:
        raise ValueError("dbt must emit exactly one MPZF_ADSO_BUNDLE")
    bundle = json.loads(messages[0], object_pairs_hook=unique_fields)
    if not isinstance(bundle, dict) or set(bundle) != {"version", "name", "files"}:
        raise ValueError("invalid ADSO bundle")
    if (
        type(bundle["version"]) is not int
        or bundle["version"] != 1
        or bundle["name"] != name
    ):
        raise ValueError("unexpected ADSO bundle version or object name")
    files = bundle["files"]
    expected = {"_adso.yml", *(f"{name}__{suffix}_view.sql" for suffix in RELATIONS)}
    if not isinstance(files, dict) or set(files) != expected:
        raise ValueError("unexpected ADSO bundle files")
    if any(
        not isinstance(content, str) or not content.strip() or "\0" in content
        for content in files.values()
    ):
        raise ValueError("invalid ADSO bundle file content")
    return files


@contextmanager
def open_directory(
    name: str | Path, parent: int | None = None, *, create: bool = False
):
    if create:
        try:
            os.mkdir(name, dir_fd=parent)
        except FileExistsError:
            pass
    handle = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        yield handle
    finally:
        os.close(handle)


def unchanged(directory: int, files: dict[str, str]) -> bool:
    if set(os.listdir(directory)) != set(files):
        return False
    for filename, content in files.items():
        info = os.stat(filename, dir_fd=directory, follow_symlinks=False)
        if not stat.S_ISREG(info.st_mode):
            return False
        handle = os.open(
            filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory
        )
        with os.fdopen(handle, "rb") as current:
            if not stat.S_ISREG(
                os.fstat(handle).st_mode
            ) or current.read() != content.encode("utf-8"):
                return False
    return True


def publish(parent: int, name: str, files: dict[str, str]) -> None:
    temporary = ".mpzf-" + uuid4().hex
    os.mkdir(temporary, mode=0o700, dir_fd=parent)
    try:
        with open_directory(temporary, parent) as staged:
            try:
                for filename, content in files.items():
                    handle = os.open(
                        filename,
                        os.O_WRONLY | os.O_CREAT | os.O_EXCL,
                        0o666,
                        dir_fd=staged,
                    )
                    with os.fdopen(handle, "wb") as output:
                        output.write(content.encode("utf-8"))
                os.rename(temporary, name, src_dir_fd=parent, dst_dir_fd=parent)
            except BaseException:
                for filename in os.listdir(staged):
                    os.unlink(filename, dir_fd=staged)
                os.rmdir(temporary, dir_fd=parent)
                raise
    except OSError as error:
        raise ValueError(f"could not publish generated ADSO {name}: {error}") from error


def restore_change_log(directory: int, filename: str) -> bool:
    backup = os.stat(CHANGE_LOG_BACKUP, dir_fd=directory, follow_symlinks=False)
    if not stat.S_ISREG(backup.st_mode):
        raise ValueError(f"{CHANGE_LOG_BACKUP} must be a regular file")
    try:
        os.link(
            CHANGE_LOG_BACKUP,
            filename,
            src_dir_fd=directory,
            dst_dir_fd=directory,
            follow_symlinks=False,
        )
    except FileExistsError:
        # A previous restore may have stopped after linking, or an editor saved.
        pass
    current = os.stat(filename, dir_fd=directory, follow_symlinks=False)
    if not os.path.samestat(backup, current):
        return False
    os.unlink(CHANGE_LOG_BACKUP, dir_fd=directory)
    return True


def upgrade_change_log(
    parent: int, directory: int, destination: Path, files: dict[str, str]
) -> bool:
    name = destination.name
    model = f"{name}__change_log_view"
    filename = f"{model}.sql"
    backup = CHANGE_LOG_BACKUP
    # Match the entire prior bundle before replacing its single obsolete model.
    legacy_sql = (
        f"{{{{ config(materialized='view', alias='{model}', tags=['mpzf_adso_{name}']) }}}}\n"
        "{% do mpzf.mpzf_guard_generated_view(this) %}\n\n"
        "select *\n"
        f"from {{{{ source('mpzf_{name}', 'change_log') }}}}\n"
    )
    legacy = {**files, filename: legacy_sql}
    if unchanged(directory, legacy):
        os.rename(filename, backup, src_dir_fd=directory, dst_dir_fd=directory)
    elif backup not in os.listdir(directory):
        return False

    installed = {**files, backup: legacy_sql}
    if unchanged(directory, installed):
        # A previous invocation published the new file before stopping.
        os.unlink(backup, dir_fd=directory)
        return False

    pending = installed.copy()
    del pending[filename]
    conflict = (
        f"{destination} already contains different files; "
        f"the prior model is preserved at {destination / backup}"
    )
    if not unchanged(directory, pending):
        # The capture may itself contain an edit made after the initial check.
        # Restore it only if the editor hasn't since published another file.
        if not restore_change_log(directory, filename):
            raise ValueError(conflict)
        return False

    temporary = ".mpzf-" + uuid4().hex
    handle = os.open(
        temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666, dir_fd=parent
    )
    try:
        with os.fdopen(handle, "wb") as output:
            output.write(files[filename].encode("utf-8"))
        # A hard link publishes atomically without overwriting an editor's save.
        os.link(temporary, filename, src_dir_fd=parent, dst_dir_fd=directory)
    except FileExistsError as error:
        raise ValueError(conflict) from error
    finally:
        os.unlink(temporary, dir_fd=parent)
    if not unchanged(directory, installed):
        raise ValueError(conflict)
    os.unlink(backup, dir_fd=directory)
    return True


def restore_change_log_before_parse(project: Path, name: str) -> None:
    # dbt parses downstream refs before emitting a bundle. Restore the original
    # model path if an interrupted upgrade stopped after capturing the old file.
    filename = f"{name}__change_log_view.sql"
    try:
        with (
            open_directory(project) as root,
            open_directory("models", root) as models,
            open_directory("adsos", models) as parent,
        ):
            fcntl.flock(parent, fcntl.LOCK_EX)
            with open_directory(name, parent) as existing:
                restore_change_log(existing, filename)
    except FileNotFoundError:
        # Fresh projects and completed upgrades have no backup to repair.
        return


def install(project: Path, name: str, files: dict[str, str]) -> bool:
    with (
        open_directory(project) as root,
        open_directory("models", root, create=True) as models,
        open_directory("adsos", models, create=True) as parent,
    ):
        # Serialize this tool's writers and use rooted descriptors to avoid symlink traversal.
        fcntl.flock(parent, fcntl.LOCK_EX)
        try:
            os.stat(name, dir_fd=parent, follow_symlinks=False)
        except FileNotFoundError:
            publish(parent, name, files)
            return True

        destination = project / "models" / "adsos" / name
        with open_directory(name, parent) as existing:
            if unchanged(existing, files):
                return False
            upgraded = upgrade_change_log(parent, existing, destination, files)
            if upgraded or unchanged(existing, files):
                return upgraded
        raise ValueError(
            f"{destination} already contains different files. Keep the existing files "
            "in the model paths so downstream refs resolve. Run "
            f"dbt run-operation mpzf.generate_adso --args '{json.dumps({'name': name})}' --log-format text "
            "with the same project, profile, and target, then merge the printed bundle in place."
        )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("name")
    parser.add_argument("--project-dir", type=Path, default=Path.cwd())
    parser.add_argument("--profiles-dir", type=Path)
    parser.add_argument("--target")
    parser.add_argument("--profile")
    parser.add_argument(
        "--dbt", default="dbt", help="path or name of the dbt 2 executable"
    )
    args = parser.parse_args()
    if not NAME.fullmatch(args.name):
        parser.error(
            "name must start with a lowercase ASCII letter and contain only lowercase letters, digits, or underscores (max 63)"
        )
    project = args.project_dir.resolve()
    if not (project / "dbt_project.yml").is_file():
        parser.error(f"dbt_project.yml is missing from {project}")

    command = [
        args.dbt,
        "run-operation",
        "mpzf.generate_adso",
        "--project-dir",
        str(project),
        "--no-use-colors",
        "--log-format",
        "text",
        "--args",
        json.dumps({"name": args.name}),
    ]
    if args.profiles_dir:
        command.extend(["--profiles-dir", str(args.profiles_dir.resolve())])
    if args.profile:
        command.extend(["--profile", args.profile])
    if args.target:
        command.extend(["--target", args.target])
    try:
        restore_change_log_before_parse(project, args.name)
        result = subprocess.run(command, capture_output=True, text=True, check=False)
        if result.returncode:
            print(result.stdout + result.stderr, file=sys.stderr, end="")
            return result.returncode
        files = read_bundle(result.stdout, args.name)
        changed = install(project, args.name, files)
    except (OSError, ValueError) as error:
        print(f"generate_adso: {error}", file=sys.stderr)
        return 1
    print(
        f"{'Generated' if changed else 'Already current'} {project / 'models' / 'adsos' / args.name}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
