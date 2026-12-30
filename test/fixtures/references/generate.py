#!/usr/bin/env python3
"""Write the reference tables next to this script. README.md has the details.

Needs: packaging, Portage's Python modules, bash, rustc, and node with npm's
semver module. Rows are chosen by shape, not at random, so a second run on the
same versions gives the same files.
"""

import json
import os
import shutil
import subprocess
import sys
import tomllib
from concurrent.futures import ThreadPoolExecutor
from itertools import combinations
from pathlib import Path

HERE = Path(__file__).resolve().parent

CLEAN_ENV = {"PATH": os.environ["PATH"], "LC_ALL": "C.UTF-8"}


def write(name, columns, rows):
    lines = ["# " + "\t".join(columns)]
    for row in rows:
        if len(row) != len(columns) or any("\t" in c or "\n" in c for c in row):
            sys.exit(f"{name}: bad row {row!r}")
        lines.append("\t".join(row))
    if len(set(lines)) != len(lines):
        sys.exit(f"{name}: a row occurs twice")
    (HERE / name).write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"{name}: {len(rows)} rows")


def boolean(value):
    return "true" if value else "false"


# requires-python.tsv: packaging


def requires_python():
    from packaging.specifiers import InvalidSpecifier, SpecifierSet

    around = {
        "3": ["2.7.18", "3.0", "3.0.1", "3.13.4", "4.0"],
        "3.13": ["3.12.9", "3.13.0", "3.13.4", "3.14.0", "4.0"],
        "3.13.4": ["3.12.9", "3.13.3", "3.13.4", "3.13.5", "3.14.0"],
    }
    pairs = []
    for op in ["~=", "==", "!=", "<=", ">=", "<", ">"]:
        for operand, versions in around.items():
            for suffix in ["", ".*"]:
                pairs += [(op + operand + suffix, v) for v in versions]
    several = {
        ">=3.9,!=3.13.4": ["3.8.20", "3.9.0", "3.13.4", "3.13.18"],
        ">=3.8,<3.14": ["3.7.9", "3.13.18", "3.14.0", "3.14.10"],
        ">=2.7, !=3.0.*, !=3.1.*": ["2.6.9", "2.7.18", "3.0.1", "3.1.5", "3.2.0"],
        ">= 3.10 , < 4": ["3.9.18", "3.10.0", "3.14.11", "4.0"],
        "~=3.10,!=3.12.*": ["3.9.18", "3.11.9", "3.12.1", "3.13.0", "4.0"],
        ">=3.9,": ["3.8.20", "3.9.0"],
        "==3.13.0.0": ["3.13", "3.13.0", "3.13.1"],
        "~=3.13.4.1": ["3.13.4", "3.13.5"],
        # Parts that a final version sorts before or after.
        ">=3.14.0rc1": ["3.13.18", "3.14.0", "3.14.1"],
        ">3.14.0rc1": ["3.13.18", "3.14.0"],
        "<3.14.0a1": ["3.13.18", "3.14.0"],
        "<=3.14.0b2": ["3.13.18", "3.14.0"],
        "==3.14.0rc1": ["3.13.18", "3.14.0"],
        "!=3.14.0rc1": ["3.13.18", "3.14.0"],
        "~=3.14.0rc1": ["3.13.18", "3.14.0", "3.14.1", "3.15.0"],
        ">=3.14.dev0": ["3.13.18", "3.14.0"],
        "<3.14.dev0": ["3.13.18", "3.14.0"],
        ">=3.14.0.post1": ["3.14.0", "3.14.1"],
        ">3.14.0.post1": ["3.14.0", "3.14.1"],
        "<=3.14.0.post1": ["3.14.0", "3.14.1"],
        "<3.14.0.post1": ["3.14.0", "3.14.1"],
        "==3.14.0.post1": ["3.14.0", "3.14.1"],
        "!=3.14.0.post1": ["3.14.0", "3.14.1"],
        # Forms that are refused by the reference, by the program, or by both.
        "===3.13.4": ["3.13.4", "3.13.5"],
        "3.13": ["3.13.0"],
        "=3.13": ["3.13.0"],
        "=>3.13": ["3.13.0"],
        ">=3.13 <4": ["3.13.0"],
        ">=three": ["3.13.0"],
        ">=": ["3.13.0"],
        "^3.13": ["3.13.0"],
    }
    pairs += [(spec, v) for spec, versions in several.items() for v in versions]
    rows = []
    for spec, version in pairs:
        try:
            answer = boolean(SpecifierSet(spec).contains(version, prereleases=True))
        except InvalidSpecifier:
            answer = "invalid"
        rows.append([spec, version, answer])
    write("requires-python.tsv", ["specifier", "version", "contains"], rows)


# versions.tsv: Portage


def versions():
    from portage.versions import vercmp

    names = [
        "0",
        "0.9",
        "1",
        "1-r1",
        "1.0",
        "1.0.0",
        "1.0-r1",
        "1.01",
        "1.1",
        "1.4",
        "1.4.1",
        "1.4.1-r2",
        "1.4.1-r10",
        "1.9",
        "1.10",
        "2",
        "2026.1.5",
        "2026.01.05",
        "2026.12.8",
        "18446744073709551615",
        "18446744073709551616.1",
    ]
    suffixed = [
        "1",
        "1a",
        "1b",
        "1.0",
        "1.0a",
        "1.0a_p1",
        "1.0_alpha",
        "1.0_alpha1",
        "1.0_alpha1_beta2",
        "1.0_beta",
        "1.0_pre2",
        "1.0_pre10",
        "1.0_rc1",
        "1.0_rc1_p2",
        "1.0_rc1-r1",
        "1.0_p",
        "1.0_p0",
        "1.0_p1",
        "1.0_p1_p2",
        "1.0_p1-r3",
        "1.0-r1",
        "1.01",
        "1.010",
        "1.1_rc1",
        "6.0",
        "6.0_p29",
    ]
    order = {-1: "<", 0: "=", 1: ">"}
    for table, versions_ in [("versions.tsv", names), ("suffixes.tsv", suffixed)]:
        rows = []
        for a, b in combinations(versions_, 2):
            result = vercmp(a, b)
            rows.append([a, order[(result > 0) - (result < 0)], b])
        write(table, ["left", "order", "right"], rows)


# pyproject.tsv: tomllib


def pyproject():
    documents = [
        "",
        '[project]\nname = "a"\n',
        '[build-system]\nrequires = ["hatchling"]\nbuild-backend = "hatchling.build"\n',
        '[build-system]\nrequires = [\n  "hatchling>=1.27", # why\n  \'hatch-vcs\',\n]\n',
        '[ build-system ]\nrequires = ["hatchling"]\n',
        '[build-system] # note\nrequires = ["hatchling"]\n',
        '\t[build-system]\n\trequires = ["hatchling"]\n',
        '["build-system"]\nrequires = ["hatchling"]\n',
        "['build-system']\nrequires = ['hatchling']\n",
        '[build-system]\n"requires" = ["hatchling"]\n',
        "[build-system]\n'requires' = ['hatchling']\n",
        '[build-system]\nrequires=["hatchling"]\n',
        '[build-system]\r\nrequires = ["hatchling"]\r\n',
        'build-system.requires = ["hatchling"]\n',
        'build-system . requires = ["hatchling"]\n',
        'build-system = { requires = ["flit_core"] }\n',
        'build-system = { requires = ["flit_core"], build-backend = "flit_core.buildapi" }\n',
        '[build-system]\nrequires = ["a # b", "c\\u0064"]\n',
        '[build-system]\nrequires = ["""\nmulti"""]\n',
        "[build-system]\nrequires = []\n",
        '[project]\ndescription = """\n[build-system]\nrequires = ["wrong"]\n"""\n\n[build-system]\nrequires = ["flit_core"]\n',
        "[project]\ndescription = '''\n[build-system]\nrequires = [\"wrong\"]\n'''\n",
        '# [build-system]\n# requires = ["wrong"]\n[project]\nname = "a"\n',
        '[tool.build-system]\nrequires = ["wrong"]\n',
        '[build-system]\nbuild-backend = "b"\n\n[tool.x]\nrequires = ["wrong"]\n',
        '[build-system.extra]\na = 1\n',
        "[build-system]\n",
        '[build-system]\nrequires = "hatchling"\n',
        "[build-system]\nrequires = [1]\n",
        '[build-system]\nrequires = ["a", 1]\n',
        '[build-system]\nrequires = { a = "b" }\n',
        "build-system = 1\n",
        '[[build-system]]\nrequires = ["hatchling"]\n',
        '[build-system]\nrequires = ["hatchling"\n',
        '[build-system\nrequires = ["hatchling"]\n',
        '[build-system]\nrequires = ["a"]\nrequires = ["b"]\n',
        '[build-system]\nrequires = ["a"]\n[build-system]\nbuild-backend = "b"\n',
        '[build-system]\nrequires = ["a" "b"]\n',
        '[project]\nname = "a\n',
        "this is not TOML\n",
    ]

    def answer(document):
        try:
            table = tomllib.loads(document)
        except tomllib.TOMLDecodeError:
            return "error"
        if "build-system" not in table:
            return None
        system = table["build-system"]
        requires = system.get("requires") if isinstance(system, dict) else None
        if isinstance(requires, list) and all(isinstance(r, str) for r in requires):
            return requires
        return "error"

    rows = [[json.dumps(d), json.dumps(answer(d))] for d in documents]
    write("pyproject.tsv", ["document", "requires"], rows)


# assignments.tsv: bash


def assignments():
    snippets = [
        'V="a b"\n',
        "V='a b'\n",
        "V=a\n",
        "V=\n",
        'V=""\n',
        "V=''\n",
        'V="a b" # note\n',
        "V='a b' # note \"\n",
        "V=a # note\n",
        "V=a#b\n",
        'V="a # b"\n',
        'V="a b"\t\n',
        'V="a";\n',
        "V='a'; W=b\n",
        'V="a" W="b"\n',
        'W="a" V="b"\n',
        '\tV="a"\n',
        'V="\n\ta\n\tb\n"\n',
        "V='\n\ta\n\tb\n' # note\n",
        'V="a\nb"',
        'V="a \\\n\tb"\n',
        "V='a \\\n\tb'\n",
        "V=a\\\nb\n",
        'V="a\\"b"\n',
        'V="a\\$b\\\\c\\nd"\n',
        "V='a\"b\\c'\n",
        "V=a\\ b\\\"c\\n\n",
        'V="it\'s"\n',
        "V='a ${PV} $PV'\n",
        'V="a ${PV} b"\n',
        "V=a-${PV}-b\n",
        '# V="wrong"\nV="a"\n',
        'W="\nV=wrong\n"\nV="a"\n',
        "W='\nV=wrong\n'\nV=\"a\"\n",
        "cat >/dev/null <<EOF\nV=wrong\nEOF\nV=\"a\"\n",
        "cat >/dev/null <<-'EOF' # \"\n\tV=wrong \"\n\tEOF\nV=\"a\"\n",
        'f() {\n\tV="wrong"\n}\nV="a"\n',
        'f() { V="wrong"; }\nV="a"\n',
        "f() (\n\tV=wrong\n)\nV=\"a\"\n",
        'function f {\n\tV="wrong"\n}\nV="a"\n',
        'f() {\n\tif true; then\n\t\tV="wrong"\n\tfi\n\techo "}"\n}\nV="a"\n',
        "f() {\n\t[[ a == }* ]] && V=wrong\n}\nV=\"a\"\n",
        'echo V=wrong >/dev/null\nV="a"\n',
        'W=(\n\tV=wrong\n\t"V=wrong"\n)\nV="a"\n',
        'if [[ ${PV} != 9999 ]]; then\n\tV="a"\nfi\n',
        'true && V="a"\n',
        "case a in\n\ta) V=a ;;\n\tb) echo ;;\nesac\nW=1\n",
        'VV="wrong"\nV_="wrong"\nV="a"\n',
        'W="x"\nV+="a"\n',
        'V="a"\nV+=" b"\n',
        'V="a"\nV+=\' b\'\nV+=c # note\n',
        # Read by the shell and refused by the program.
        'V="a"${PV}\n',
        "V='a'\"b\"\n",
        'V=a"b"\n',
        'V="a"b\n',
    ]
    # The program does not run or expand V here. W shows where V ends.
    snippets_before_w = [
        'V="${PV%"W=c"}"',
        'V="${NONE:-"a W=c"} c"',
        "V=${NONE:-a W=c}",
        "V=${PV#'W=c }'}",
        'V="$(echo "a W=c") c"',
        "V=$(echo a; W=c; echo ')')",
        'V="$(cat <<X\nW=c \"\nX\n)"',
        'V="$((1 + (2 * 3)))"',
        "V=$((1 + 2))",
        'V="`echo "a W=c"`"',
        "V=`W=c; echo a`",
        "V=$'a\\' W=c'",
        "V=(a 'b )' W=c)",
        "(( V = 1 << 2 ))",
        "[[ a =~ ^(a|b)$ && 1 < 2 ]]",
        "V=<(echo W=c)",
    ]
    snippets_before_w = [s + "\nW=b # " + '"' + "\n" for s in snippets_before_w]
    rows = [[json.dumps(s), "V", json.dumps(bash_value(s, "V"))] for s in snippets]
    rows += [[json.dumps(s), "W", json.dumps(bash_value(s, "W"))] for s in snippets_before_w]
    rows += [[json.dumps(s), "BDEPEND", json.dumps(bash_value(s, "BDEPEND"))] for s in added_dependencies()]
    write("assignments.tsv", ["text", "variable", "value"], rows)


def added_dependencies():
    """What the program writes for a missing dependency. A test compares it."""
    go = ">=dev-lang/go-1.26.5:="
    return [
        f'BDEPEND="app-arch/zstd"\nBDEPEND+=" {go}"\n',
        "inherit go-module\nBDEPEND='\n\tapp-arch/zstd\n\tdev-vcs/git\n' # tools\n"
        f'BDEPEND+=" {go}"\nRDEPEND="x/y"\n',
        f'BDEPEND=app-arch/zstd\nBDEPEND+=" dev-vcs/git"\nBDEPEND+=" {go}"\nIUSE="a"\n',
        f'BDEPEND="app-arch/zstd"\nBDEPEND+=" {go}"\n'
        'if true; then\n\tBDEPEND+=" dev-vcs/git"\nfi\n',
        f'BDEPEND="${{RDEPEND}}"\nBDEPEND+=" {go}"\n',
        f'inherit go-module \\\n\txdg\n\nBDEPEND="{go}"\n\nSLOT="0"\n',
    ]


def bash_value(snippet, variable):
    # References to other variables stay as written, like in the program.
    script = (
        "inherit() { :; }\n"
        "PV='${PV}'\nRDEPEND='${RDEPEND}'\nPYTHON_DEPS='${PYTHON_DEPS}'\n"
        'eval "$1" >/dev/null || true\n'
        'if [[ -v $2 ]]; then printf "%s" "${!2}"; else exit 9; fi\n'
    )
    run = subprocess.run(
        ["bash", "--norc", "--noprofile", "-c", script, "bash", snippet, variable],
        capture_output=True,
        env=CLEAN_ENV,
        text=True,
    )
    if run.returncode == 9:
        return None
    if run.returncode != 0 or run.stderr:
        sys.exit(f"bash failed for {snippet!r}: {run.stderr}")
    return run.stdout


# atoms.tsv: Portage


def atoms():
    from portage.dep import Atom, match_from_list, use_reduce

    strings = [
        "a/b",
        "a/b c/d",
        "a/b\n\tc/d\n",
        ">=a/b-1.2",
        ">=a/b-1.2:=",
        "a/b:0=",
        "a/b:0/1.2=",
        ">=a/b-1.2:=[x,y]",
        "a/b[x,-y,z?,w=,!v?]",
        "a/b[x(+),y(-)]",
        "x? ( a/b )",
        "!x? ( a/b ) c/d",
        "x? ( y? ( a/b ) c/d )",
        "|| ( a/b c/d )",
        "|| ( ( a/b c/d ) e/f )",
        "( a/b c/d )",
        "!a/b",
        "!!<a/b-2",
        "a/b-c",
        "a/b-c1",
        "a/b-1cd",
        "a/b_c+d",
        "a-b/c-d-2ef",
        ">=a/b-c-1.2.3-r1",
        "~a/b-1.2",
        "=a/b-1.2*",
        "=a/b-1.2-r3",
        "<a/b-1.2_beta3",
        "a/b::gentoo",
    ]
    rows = []
    for s in strings:
        parts = use_reduce(s, matchall=True, flat=True)
        found = [Atom(p, allow_repo=True).cp for p in parts if p != "||"]
        rows.append(["packages", json.dumps(s), json.dumps(sorted(set(found)))])
    tested = ["1", "1.1", "1.2", "1.2-r1", "1.2.0", "1.2.1", "1.10", "2"]
    for op in ["", ">=", "<=", ">", "<", "=", "~"]:
        atom = op + "a/b" + ("-1.2" if op else "")
        for version in tested:
            answer = bool(match_from_list(atom, ["a/b-" + version]))
            rows.append(["matches " + version, json.dumps(atom), boolean(answer)])
    write("atoms.tsv", ["question", "text", "answer"], rows)

    # Which versions provide an atom, with the slot of each version.
    provided = [
        ("1", "0"),
        ("1.2", "0"),
        ("1.2-r1", "0/1.2"),
        ("1.2-r10", "0"),
        ("1.2_p1", "0"),
        ("1.2_rc3", "1"),
        ("1.2a", "0"),
        ("1.2.0", "0"),
        ("1.2.1", "1"),
        ("1.20", "1/5"),
        ("6.0_p29", "0"),
        ("6.0_p29-r2", "6/0"),
    ]
    wanted = ["a/b", "a/b:0", "a/b:0=", "a/b:=", "a/b:*", "a/b:1", "a/b:1/5", "a/b:1/5=", "a/b:1/1", "a/b:0/1.2", "a/b:6/0="]
    wanted += [op + "a/b-1.2" for op in [">=", "<=", ">", "<", "=", "~"]]
    wanted += [">=a/b-1.2_rc3", "<a/b-1.2_rc3", "~a/b-1.2_p1", "=a/b-1.2-r1", ">=a/b-1.2-r1", ">=a/b-6.0", "<a/b-6.0_p30", "=a/b-6.0_p29", "~a/b-6.0_p29"]
    wanted += ["=a/b-1*", "=a/b-1.2*", "=a/b-1.2-r1*", "=a/b-1.2_p*", "=a/b-6*", "=a/b-6.0_p2*", "=a/b-1.2*:1", ">=a/b-1.2:0=", ">=a/b-1.2:1/5="]
    rows = []
    for atom in wanted:
        for version, slot in provided:
            answer = bool(match_from_list(atom, [f"a/b-{version}:{slot}"]))
            rows.append([atom, version, slot, boolean(answer)])
    write("provides.tsv", ["atom", "version", "slot", "answer"], rows)


# cfg.tsv: rustc


def conditions():
    targets = [
        "x86_64-unknown-linux-gnu",
        "x86_64-apple-darwin",
        "x86_64-unknown-freebsd",
        "x86_64-pc-windows-msvc",
        "wasm32-unknown-unknown",
    ]
    atoms = [
        "unix",
        "windows",
        "true",
        "false",
        'target_os = "linux"',
        'target_os = "macos"',
        'target_os = "freebsd"',
        'target_os = "windows"',
        'target_os = "android"',
        'target_family = "unix"',
        'target_family = "windows"',
        'target_family = "wasm"',
        'target_env = "gnu"',
        'target_env = "msvc"',
        'target_env = "musl"',
        'target_arch = "x86_64"',
        'target_arch = "wasm32"',
    ]
    shapes = atoms + [f"not({a})" for a in atoms]
    shapes += [
        "any()",
        "all()",
        "not(any())",
        "not(all())",
        "any(unix)",
        "all(unix)",
        "any(unix,)",
        "all(unix,)",
        "not(unix,)",
        "any(unix, )",
        "any(unix,windows)",
        "any(unix, windows,)",
        "all(unix, windows)",
        "any(true, windows)",
        "any(false, windows)",
        "all(true, windows)",
        "all(false, windows)",
        "any(not(unix), not(windows))",
        "all(not(unix), not(windows))",
        "not(any(unix, windows))",
        "not(all(unix, windows))",
        "not(not(unix))",
        'all(unix, not(target_os = "macos"))',
        'all(unix, not(any(target_os = "macos", target_os = "freebsd")))',
        'any(target_os = "linux", all(windows, target_env = "msvc"))',
        'all(target_arch = "x86_64", any(target_os = "linux", target_os = "macos",),)',
        'all(target_arch="x86_64",target_os="linux")',
        " unix ",
        "any( unix , windows )",
        # Not conditions.
        "any(,)",
        "any(unix,,)",
        "any(unix windows)",
        "not()",
        "not(unix, windows)",
        "any(unix",
        "",
    ]
    with ThreadPoolExecutor() as pool:
        held = {(s, t): pool.submit(cfg_value, s, t) for s in shapes for t in targets}
    rows = [[f"cfg({s})", " ".join(held[s, t].result() for t in targets)] for s in shapes]
    write("cfg.tsv", ["condition", "linux macos bsd windows wasm"], rows)


def cfg_value(shape, target):
    source = f"#![feature(no_core)]\n#![no_core]\n#[cfg({shape})]\nmod held {{}}\n"
    run = subprocess.run(
        ["rustc", "-Zunpretty=expanded", "--crate-type=lib", "--target", target, "-"],
        input=source,
        capture_output=True,
        env=CLEAN_ENV | {"RUSTC_BOOTSTRAP": "1"},
        text=True,
    )
    if run.returncode != 0:
        if "core" in run.stderr and "can't find crate" in run.stderr:
            sys.exit(f"rustc failed for {shape!r}: {run.stderr}")
        return "invalid"
    return boolean("mod held" in run.stdout)


# engines.tsv: npm's semver


def engines():
    ranges = [
        "20",
        "20.19",
        "20.19.0",
        "v20.19.0",
        "=20.19.0",
        ">=20",
        ">=20.19",
        ">=20.19.0",
        ">= 20.19.0",
        ">=v20.19.0",
        "^20",
        "^20.19",
        "^20.19.0",
        "^0.2.3",
        "^0",
        "~20.19.0",
        "~20",
        "20.x",
        "20.*",
        "*",
        "",
        "x",
        ">20",
        ">20.19.0",
        "<21",
        "<=20.19.0",
        ">=18 <21",
        ">=18.0.0 <21.0.0",
        "18 - 20",
        "18.0.0 - 20.1.0",
        "^18 || ^20",
        "^20.19.0 || >=22.12.0",
        ">=22.12.0 || ^20.19.0",
        "^20.19.0||>=22.12.0",
        "18||20||22",
        " >=20.19.0 ",
        "20 || *",
        "20 ||",
        "|| 20",
        ">=20,<22",
        ">=20.19.0-rc.1",
        "20.19.0+build",
        "1.2.3.4",
        ">=node",
        "lts",
    ]
    npm = shutil.which("npm") or sys.exit("npm is missing")
    module = Path(npm).resolve().parents[1] / "node_modules" / "semver"
    script = (
        "const semver = require(process.argv[1]);"
        "const min = r => { try { return semver.minVersion(r)?.version ?? 'none' } catch { return 'invalid' } };"
        "console.log(JSON.stringify(JSON.parse(process.argv[2]).map(min)))"
    )
    run = subprocess.run(
        ["node", "-e", script, str(module), json.dumps(ranges)],
        capture_output=True,
        env=CLEAN_ENV,
        text=True,
        check=True,
    )
    rows = [[json.dumps(r), v] for r, v in zip(ranges, json.loads(run.stdout), strict=True)]
    write("engines.tsv", ["range", "lowest"], rows)


if __name__ == "__main__":
    requires_python()
    versions()
    pyproject()
    assignments()
    atoms()
    conditions()
    engines()
