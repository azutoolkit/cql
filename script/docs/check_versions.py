"""Check that the versions the docs name are the ones in shard.yml, so a page cannot keep an old install snippet."""
# Reads `version` and the `crystal` floor from shard.yml, then reads README.md, every page in docs/ and script/api-docs:
# - a `cql:` dependency must be pinned `~> MAJOR.MINOR` of the current version;
# - no `0.0.N` version and no "pre-1.0" may be left (CQL is 1.x);
# - "Crystal X.Y.Z or later" and the README's Crystal badge must name the `crystal:` floor.
# V1_READINESS.md and CHANGELOG.md are history and are not read.
#
# Usage: python3 script/docs/check_versions.py           (from the repository root; exits 1 on any problem)
#        python3 script/docs/check_versions.py --write   (script/release: rewrites the `cql:` pins and prints the
#                                                         files it changed, one per line)
import os
import re
import sys

PIN = re.compile(r"^(\s*)cql:\s*\n(?:\1\s+(?!version:).*\n){0,3}?\1\s+version:[ \t]*([^\n#]+?)[ \t]*(?=\r?$|[ \t]#)", re.M)
OLD_VERSION = re.compile(r"(?<![\d.])0\.0\.\d+(?![\d.])")
PRE_V1 = re.compile(r"pre-1\.0", re.I)
CRYSTAL_FLOOR = re.compile(r"Crystal\s+(\d+\.\d+\.\d+)\s+or\s+(?:later|newer)|Crystal ≥ (\d+\.\d+\.\d+)|crystal-%E2%89%A5%20(\d+\.\d+\.\d+)")


def manifest(text):
    """Return (version, crystal floor) from the text of shard.yml."""
    version = re.search(r"^version:\s*['\"]?([\d.]+)", text, re.M)
    crystal = re.search(r"^crystal:\s*['\"]?\s*>=\s*([\d.]+)", text, re.M)
    if not version:
        raise SystemExit("shard.yml: no `version:`")
    return version.group(1), crystal.group(1) if crystal else None


def pin_for(version):
    """Return the dependency pin the docs show for *version*: `~> MAJOR.MINOR`."""
    major, minor = version.split(".")[:2]
    return f"~> {major}.{minor}"


def line_of(text, position):
    """Return the 1-based line of *position* in *text*."""
    return text.count("\n", 0, position) + 1


def problems(path, text, version, crystal):
    """Return the version problems of one file as `path:line: message` strings."""
    found, pin = [], pin_for(version)
    for match in PIN.finditer(text):
        if match.group(2).strip("'\"") != pin:
            found.append(f"{path}:{line_of(text, match.start(2))}: cql is pinned `{match.group(2)}`; "
                         f"shard.yml is at {version}, so write `{pin}`")
    for match in OLD_VERSION.finditer(text):
        found.append(f"{path}:{line_of(text, match.start())}: `{match.group(0)}` is a version from before 1.0")
    for match in PRE_V1.finditer(text):
        found.append(f"{path}:{line_of(text, match.start())}: \"{match.group(0)}\": CQL is at {version}")
    for match in CRYSTAL_FLOOR.finditer(text):
        named = next(group for group in match.groups() if group)
        if named != crystal:
            found.append(f"{path}:{line_of(text, match.start())}: names Crystal {named}; "
                         f"shard.yml requires {crystal} or later")
    return found


def with_pins(text, version):
    """Return *text* with every `cql:` dependency pinned for *version*."""
    pin = pin_for(version)
    return PIN.sub(lambda match: match.group(0)[:match.start(2) - match.start()] + pin
                   + match.group(0)[match.end(2) - match.start():], text)


def files():
    """Return the files that are checked: the README, the docs pages and the API landing page's script."""
    pages = [os.path.join(root, name) for root, _, names in os.walk("docs") for name in names if name.endswith(".md")]
    return [path for path in ["README.md", "script/api-docs", *sorted(pages)] if os.path.isfile(path)]


def main():
    """Check the files, or with --write rewrite their pins; exit 1 when a problem is left."""
    version, crystal = manifest(open("shard.yml", encoding="utf-8").read())
    if sys.argv[1:] == ["--write"]:  # the release: needs the version only, so an unreadable floor cannot stop it
        for path in files():
            text = open(path, encoding="utf-8").read()
            pinned = with_pins(text, version)
            if pinned != text:
                with open(path, "w", encoding="utf-8") as out:
                    out.write(pinned)
                print(path)
        return
    if sys.argv[1:]:
        raise SystemExit("usage: python3 script/docs/check_versions.py [--write]")
    if crystal is None:
        raise SystemExit("shard.yml: no `crystal: '>= X.Y.Z'`")
    found = [problem for path in files() for problem in problems(path, open(path, encoding="utf-8").read(), version, crystal)]
    for problem in found:
        print(problem)
    print(f"{len(files())} files against shard.yml {version} (Crystal >= {crystal}): {len(found)} problems")
    sys.exit(1 if found else 0)


if __name__ == "__main__":
    main()
