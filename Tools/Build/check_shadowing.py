#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.10"
# dependencies = ["clang==21.1.7"]
# ///
"""Finds names that Windows' compiler rejects and the Mac and Linux compilers accept.

Unreal makes it an error on Windows when a local name hides a class member (C4458), a global one
(C4459), or another local one (C4456, C4457). Clang's own warnings miss most of these when the member
is inherited, so this reads the code with Clang's parser and applies Microsoft's rule.

Usage: check_shadowing.py [project folder]        About half a minute. Nothing is compiled.
"""

import collections
import concurrent.futures
import json
import os
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

from clang import cindex
from clang.cindex import CursorKind as K

HERE = Path(__file__).resolve().parent
METHODS = {K.CXX_METHOD, K.CONSTRUCTOR, K.DESTRUCTOR, K.CONVERSION_FUNCTION}
FUNCTIONS = METHODS | {K.FUNCTION_DECL, K.FUNCTION_TEMPLATE, K.LAMBDA_EXPR}
CLASSES = {K.CLASS_DECL, K.STRUCT_DECL, K.CLASS_TEMPLATE, K.CLASS_TEMPLATE_PARTIAL_SPECIALIZATION, K.UNION_DECL}
SCOPES = {K.COMPOUND_STMT, K.FOR_STMT, K.CXX_FOR_RANGE_STMT, K.IF_STMT, K.WHILE_STMT, K.SWITCH_STMT}
Local = collections.namedtuple("Local", "file line column name")


def kind(cursor):
    try:
        return cursor.kind
    except ValueError:  # Newer than the Python bindings
        return None


def members(cls, cache):
    """Every data member of a class and its bases. Microsoft's rule counts the private ones too."""
    cls = cls.get_definition() or cls
    key = cls.get_usr()
    if key not in cache:
        found = cache[key] = {}
        for child in cls.get_children():
            if kind(child) in (K.FIELD_DECL, K.VAR_DECL):
                found[child.spelling] = cls.spelling
            elif kind(child) == K.CXX_BASE_SPECIFIER:
                for name, owner in members(child.type.get_declaration(), cache).items():
                    found.setdefault(name, owner)
    return cache[key]


def scan(job):
    path, options, directory, source, library = job
    if not cindex.Config.loaded:
        cindex.Config.set_library_file(library)
    os.chdir(directory)
    unit = cindex.Index.create().parse(path, args=options)
    errors = sorted((d for d in unit.diagnostics if d.severity >= cindex.Diagnostic.Error), key=lambda d: -d.severity)
    error = (errors[0].severity == cindex.Diagnostic.Fatal, str(errors[0])) if errors else None
    problems, locals_, globals_, cache = {}, set(), {}, {}
    spaces, opened = collections.defaultdict(dict), collections.defaultdict(set)

    def place(cursor):
        at = cursor.location
        return at.file.name, at.line, at.column

    def walk(cursor, cls, static, scopes):
        what = kind(cursor)
        if what in CLASSES:
            for child in cursor.get_children():
                walk(child, cursor, False, [])
            return
        if what in FUNCTIONS:
            if what in METHODS or (what == K.FUNCTION_TEMPLATE and kind(cursor.semantic_parent) in CLASSES):
                cls, static, scopes = cursor.semantic_parent, cursor.is_static_method(), []
                if not cursor.is_definition():
                    return
            elif what != K.LAMBDA_EXPR:
                cls, scopes = None, []
                if not cursor.is_definition():
                    return
            scopes = scopes + [{}]
        elif what in SCOPES:
            scopes = scopes + [{}]
        elif what in (K.VAR_DECL, K.PARM_DECL) and cursor.spelling:
            name = cursor.spelling
            if scopes:
                at = Local(*place(cursor), name)
                locals_.add(at)
                hidden = next((s[name] for s in reversed(scopes[:-1]) if name in s), None)
                if hidden:
                    problems[at] = f"hides the local '{name}' on line {hidden}"
                elif cls is not None and not static and name in members(cls, cache):
                    problems[at] = f"hides {members(cls, cache)[name]}::{name}"
                for child in cursor.get_children():
                    walk(child, cls, static, scopes)
                scopes[-1][name] = at.line
                return
            if what == K.VAR_DECL and kind(cursor.semantic_parent) not in CLASSES:
                globals_[name] = place(cursor)
        for child in cursor.get_children():
            walk(child, cls, static, scopes)

    def top(cursor, space=None):
        for child in cursor.get_children():
            file = child.location.file
            if file and file.name.startswith(source):
                if kind(child) == K.NAMESPACE and child.spelling:
                    # Names in a named namespace are not global, unless a file opens it. The code in
                    # it still has locals.
                    before = dict(globals_)
                    globals_.clear()
                    top(child, child.spelling)
                    spaces[child.spelling].update(globals_)
                    globals_.clear()
                    globals_.update(before)
                elif kind(child) == K.USING_DIRECTIVE:
                    opened[space].add([c.spelling for c in child.get_children()][-1])
                elif kind(child) in (K.NAMESPACE, K.LINKAGE_SPEC, K.UNEXPOSED_DECL):
                    top(child, space)
                else:
                    walk(child, None, False, [])

    top(unit.cursor)
    # "using namespace" outside any function makes the names in that namespace global, and those in
    # each namespace that it opens itself.
    waiting, seen = list(opened[None]), set()
    while waiting:
        space = waiting.pop()
        if space not in seen:
            seen.add(space)
            waiting += opened[space]
            for name, at in spaces[space].items():
                globals_.setdefault(name, at)
    return path, error, problems, locals_, globals_


def arguments(settings, directory):
    """The compiler arguments in one of Unreal's response files, without the input and output files."""
    words, result = iter(shlex.split((Path(directory) / settings).read_text())), []
    for word in words:
        if word.startswith("@"):
            result += arguments(word[1:], directory)
        elif word in ("-o", "-MF", "-MT", "-MQ"):
            next(words)
        elif word not in ("-c", "-MD", "-MMD", "-Werror") and not word.endswith((".cpp", ".mm", ".c")):
            result.append(word)
    return result


def compile_commands(project, engine):
    with tempfile.TemporaryDirectory() as folder:
        result = subprocess.run(
            [HERE / "mac/ubt.sh", engine / "Build/BatchFiles/RunUBT.sh", "-Mode=GenerateClangDatabase", f"-Project={project}",
             f"{project.stem}Editor", "Mac", "Development", "-WaitMutex", f"-OutputDir={folder}"], capture_output=True, text=True)
        if result.returncode:
            sys.exit(result.stdout[-3000:] + "UnrealBuildTool could not list the compile settings")
        return json.loads((Path(folder) / "compile_commands.json").read_text())


def parser_library():
    developer = subprocess.run(["xcode-select", "-p"], check=True, capture_output=True, text=True).stdout.strip()
    return f"{developer}/Toolchains/XcodeDefault.xctoolchain/usr/lib/libclang.dylib"


def main():
    root = Path(sys.argv[1] if len(sys.argv) > 1 else HERE.parents[3]).resolve()
    project = next(root.glob("*.uproject"))
    sources = (f"{root}/Source/", f"{root}/Plugins/UnrealJiffies/Source/")
    engine = Path(os.environ.get("JIFFIES_ENGINE_SOURCE", "/Users/Shared/Epic Games/UE_5.9")) / "Engine"
    library = parser_library()

    jobs = []
    for entry in compile_commands(project, engine):
        source = next((prefix for prefix in sources if entry["file"].startswith(prefix)), None)
        if source:
            settings = entry["command"].split('@"', 1)[1].rstrip('"')
            jobs.append((entry["file"], [*arguments(settings, entry["directory"]), "-w"], entry["directory"], source, library))
    if not jobs:
        sys.exit("UnrealBuildTool listed no project source files")
    print(f"reading {len(jobs)} files", flush=True)

    problems, names, declared = {}, collections.defaultdict(set), collections.defaultdict(dict)
    failed = False
    with concurrent.futures.ProcessPoolExecutor(max(1, (os.cpu_count() or 2) - 4)) as pool:
        for path, error, found, locals_, globals_ in pool.map(scan, jobs):
            source = next(prefix for prefix in sources if path.startswith(prefix))
            if error:
                # Some files compile only when Unreal joins them with others. The rest of the file is still read.
                failed |= error[0]
                print(f"{'cannot read' if error[0] else 'read only partly'}: {path[len(source):]}: {error[1].split('error: ')[-1]}")
            module = path[len(source):].split("/")[0]
            problems |= found
            names[module] |= locals_
            for name, at in globals_.items():
                declared[module].setdefault(name, at)
    # Unreal compiles several files as one, and which ones changes, so a global in any .cpp file can
    # reach any other. Headers come first, so only another header's globals reach them.
    for module, found in names.items():
        for at in found:
            if at.name in declared[module] and at not in problems:
                file, line, _ = declared[module][at.name]
                if at.file.endswith(".h") and not file.endswith(".h"):
                    continue
                problems[at] = f"hides the global '{at.name}' at {file[len(str(root)) + 1:]}:{line}"
    for at, problem in sorted(problems.items()):
        print(f"{at.file[len(str(root)) + 1:]}:{at.line}:{at.column}: '{at.name}' {problem}")
    print(f"{len(problems)} hidden names")
    sys.exit(1 if problems or failed else 0)


if __name__ == "__main__":
    main()
