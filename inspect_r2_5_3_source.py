import os, sys, ast, hashlib, traceback, re, json, shutil

REPORT_PATH = os.environ.get("INSPECT_REPORT_PATH")
TEST_ROOT   = os.environ.get("INSPECT_TEST_ROOT")
PROJ_PATH   = os.environ.get("INSPECT_PROJ_PATH")
RUN_ID      = os.environ.get("INSPECT_RUN_ID", "")

CONTRACT_KEYS = [
    "REPORT_RUN_ID",
    "SECTION_STATUS_0", "SECTION_STATUS_1",
    "SECTION_STATUS_6", "SECTION_STATUS_7",
    "SECTION_STATUS_8", "SECTION_STATUS_9",
    "FILE_READ_file_manager.py",
    "FILE_AST_file_manager.py",
    "FILE_AST_process_document_dialog.py",
    "FILE_AST_process_service.py",
    "FILE_AST_TOTAL_COUNT",
    "FINAL_MARKER",
]

SECTIONS = [
    ("0", "Isolation setup (TEST_ROOT + marker only)"),
    ("1", "FileManager read"),
    ("6", "_build_ui AST"),
    ("7", "process_document AST"),
    ("8", "FileManager AST"),
    ("9", "C7_PARTIAL duplicates"),
]
SECTION_NUMBERS = [s[0] for s in SECTIONS]

FILES = {
    "file_manager.py":            os.path.join(PROJ_PATH or "", "core", "file_manager.py"),
    "process_service.py":         os.path.join(PROJ_PATH or "", "core", "process_service.py"),
    "process_document_dialog.py": os.path.join(PROJ_PATH or "", "ui", "dialogs", "process_document_dialog.py"),
}

state = {
    "section": {},
    "file_read": {},
    "file_ast": {},
    "file_manager_total": 0,
    "runtime_error": False,
    "traceback_present": False,
    "test_root_cleanup": "NOT_STARTED",
    "test_root_created_by_us": False,
}

detail_lines = []

def detail(t=""):
    s = str(t)
    for k in CONTRACT_KEYS:
        if s.startswith(k + "=") or s.startswith(k + " "):
            s = "DETAIL_" + s
            break
    detail_lines.append(s)

def read_source_strict(path):
    if not os.path.isfile(path):
        return None, "READ_MISSING", None
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            src = f.read()
    except UnicodeDecodeError as e:
        return None, "READ_ERROR", f"UnicodeDecodeError: {e}"
    except Exception as e:
        return None, "READ_ERROR", str(e)
    if src == "":
        return "", "READ_EMPTY", None
    return src, "READ_OK", None

def direct_scope_functions(source):
    tree = ast.parse(source)
    found = []
    def add(node, qualified, cls):
        decos = [d.lineno for d in getattr(node, "decorator_list", [])]
        start = min(decos + [node.lineno]) if decos else node.lineno
        end = getattr(node, "end_lineno", None)
        found.append({
            "name": qualified,
            "bare_name": node.name,
            "class": cls,
            "start": start,
            "end": end,
        })
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            add(node, node.name, None)
        elif isinstance(node, ast.ClassDef):
            for child in node.body:
                if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    add(child, f"{node.name}.{child.name}", node.name)
    return found

def inspect_file_ast(name, path):
    src, st, err = read_source_strict(path)
    rec = {"read": st, "ast": "AST_SKIPPED", "read_error": err,
           "ast_error": None, "source": src, "functions": []}
    if st != "READ_OK":
        return rec
    try:
        rec["functions"] = direct_scope_functions(src)
        rec["ast"] = "AST_OK"
    except Exception as e:
        rec["ast"] = "AST_FAILED"
        rec["ast_error"] = str(e)
    return rec

def find_target(source, target):
    funcs = direct_scope_functions(source)
    matches = [f for f in funcs if f["name"] == target or f["name"].endswith("." + target)]
    if len(matches) == 0:
        return None, "TARGET_NOT_FOUND"
    if len(matches) > 1:
        return None, f"TARGET_AMBIGUOUS: {len(matches)}"
    item = matches[0]
    if item["end"] is None:
        return None, "END_LINE_UNAVAILABLE"
    lines = source.splitlines()
    return {"name": item["name"], "start": item["start"], "end": item["end"],
            "block": lines[item["start"]-1:item["end"]]}, "AST_OK"

def sect_0_isolation():
    if not TEST_ROOT:
        raise RuntimeError("TEST_ROOT missing")

    try:
        os.mkdir(TEST_ROOT)
    except FileExistsError:
        raise RuntimeError(f"TEST_ROOT_EXISTS_NOT_OWNED: {TEST_ROOT}")
    except OSError as e:
        raise RuntimeError(f"TEST_ROOT_CREATE_FAILED: {e}")

    state["test_root_created_by_us"] = True
    detail(f"DETAIL_TEST_ROOT_CREATED={TEST_ROOT}")
    detail(f"DETAIL_TEST_ROOT_OWNER={RUN_ID}")

    marker = os.path.join(TEST_ROOT, ".owner_marker")
    try:
        fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        raise RuntimeError(f"MARKER_EXISTS_IN_OWNED_ROOT: {marker}")
    try:
        os.write(fd, RUN_ID.encode("ascii"))
        os.fsync(fd)
    finally:
        os.close(fd)
    detail(f"DETAIL_TEST_MARKER_CREATED={marker}")

def sect_1_read():
    src, st, err = read_source_strict(FILES["file_manager.py"])
    state["file_read"]["file_manager.py"] = {"read": st, "source": src, "error": err}
    detail(f"DETAIL_FILE_MANAGER_READ={st}")
    if err:
        detail(f"DETAIL_FILE_MANAGER_READ_ERROR={err}")
    if st != "READ_OK":
        raise RuntimeError(f"READ_FAILED: {st}")

def sect_6_build_ui():
    rec = state["file_ast"]["process_document_dialog.py"]
    if rec["read"] != "READ_OK":
        raise RuntimeError(f"READ_FAILED: {rec['read']}")
    res, st = find_target(rec["source"], "_build_ui")
    if st != "AST_OK":
        raise RuntimeError(f"AST_FAILED: {st}")
    detail(f"DETAIL_BUILD_UI_START={res['start']} END={res['end']} LINES={len(res['block'])}")

def sect_7_process_document():
    rec = state["file_ast"]["process_service.py"]
    if rec["read"] != "READ_OK":
        raise RuntimeError(f"READ_FAILED: {rec['read']}")
    res, st = find_target(rec["source"], "process_document")
    if st != "AST_OK":
        raise RuntimeError(f"AST_FAILED: {st}")
    detail(f"DETAIL_PROCESS_DOC_START={res['start']} END={res['end']} LINES={len(res['block'])}")

def sect_8_file_manager():
    rec = state["file_ast"]["file_manager.py"]
    if rec["read"] != "READ_OK":
        raise RuntimeError(f"READ_FAILED: {rec['read']}")
    if rec["ast"] != "AST_OK":
        raise RuntimeError(f"AST_FAILED: {rec['ast']}")
    state["file_manager_total"] = len(rec["functions"])
    if state["file_manager_total"] == 0:
        raise RuntimeError("AST_EMPTY: no functions extracted")
    for item in rec["functions"]:
        detail(f"DETAIL_FM_FUNC={item['name']} START={item['start']} END={item['end']}")
    detail(f"DETAIL_FM_TOTAL={state['file_manager_total']}")

def sect_9_duplicates():
    all_dups = []
    for name, rec in state["file_ast"].items():
        if rec["read"] != "READ_OK":
            raise RuntimeError(f"READ_FAILED: {name}")
        if rec["ast"] != "AST_OK":
            raise RuntimeError(f"AST_FAILED: {name}")

        local_dups = []
        bare_counts = {}
        for f in rec["functions"]:
            bn = f["bare_name"]
            bare_counts.setdefault(bn, []).append(f)

        for bn, items in bare_counts.items():
            if len(items) > 1:
                qualified = [i["name"] for i in items]
                detail(f"DETAIL_DUPLICATE_BARE_{name}={bn} in {qualified}")
                local_dups.append(f"{name}:{bn}({','.join(qualified)})")

        detail(f"DETAIL_DUPLICATES_{name}={'NONE' if not local_dups else 'FOUND'}")
        all_dups.extend(local_dups)

    detail("DETAIL_C7_SCOPE=TOP_LEVEL_AND_DIRECT_CLASS_METHODS_ONLY")
    detail("DETAIL_C7_RESULT=C7_PARTIAL")
    detail("DETAIL_C7_COMPARISON_BASIS=BARE_NAME")
    if all_dups:
        raise RuntimeError("DUPLICATE_FUNCTIONS: " + "; ".join(all_dups))

def run_section(num, title, fn):
    detail(""); detail("=" * 70); detail(f"DETAIL_SECTION_{num} {title}"); detail("=" * 70)
    try:
        fn()
        state["section"][num] = "OK"
    except Exception as e:
        detail(f"DETAIL_SECTION_{num}_ERROR={e}")
        state["section"][num] = "FAIL"

def safe_cleanup_test_root():
    try:
        if not TEST_ROOT or not os.path.isdir(TEST_ROOT):
            state["test_root_cleanup"] = "NOT_PRESENT"
            return

        marker = os.path.join(TEST_ROOT, ".owner_marker")
        marker_owner = None
        marker_readable = False

        if os.path.exists(marker):
            try:
                with open(marker, "r", encoding="ascii") as f:
                    marker_owner = f.read().strip()
                marker_readable = True
            except Exception:
                marker_readable = False

        if marker_readable and marker_owner == RUN_ID and state["test_root_created_by_us"]:
            shutil.rmtree(TEST_ROOT)
            state["test_root_cleanup"] = "REMOVED"
            return

        if not marker_readable and state["test_root_created_by_us"]:
            shutil.rmtree(TEST_ROOT)
            state["test_root_cleanup"] = "REMOVED_BY_CREATION"
            return

        if marker_readable and marker_owner != RUN_ID:
            state["test_root_cleanup"] = f"NOT_OWNED_OWNER={marker_owner}"
            return

        if marker_readable and marker_owner == RUN_ID and not state["test_root_created_by_us"]:
            state["test_root_cleanup"] = "NOT_OWNED_MATCHING_MARKER_BUT_NOT_CREATED"
            return

        state["test_root_cleanup"] = "NOT_OWNED_NO_MARKER"
    except Exception as e:
        state["test_root_cleanup"] = f"CLEANUP_ERROR: {e}"
    finally:
        detail(f"DETAIL_TEST_ROOT_CLEANUP={state['test_root_cleanup']}")
        detail(f"DETAIL_TEST_ROOT_OWNED_BY_US={state['test_root_created_by_us']}")

def write_final_summary():
    lines = list(detail_lines)
    for num, title in SECTIONS:
        lines.append(f"CONTRACT_SECTION_{num}={title}")
    lines.append(f"CONTRACT_KEY_COUNT={len(CONTRACT_KEYS)}")

    lines.append("")
    lines.append("=== FINAL SUMMARY ===")
    lines.append(f"REPORT_RUN_ID={RUN_ID}")
    for num in SECTION_NUMBERS:
        lines.append(f"SECTION_STATUS_{num}={state['section'].get(num, 'FAIL')}")
    lines.append(f"FILE_READ_file_manager.py={state['file_read'].get('file_manager.py', {}).get('read', 'READ_MISSING')}")
    for name in ("file_manager.py", "process_document_dialog.py", "process_service.py"):
        rec = state["file_ast"].get(name, {})
        lines.append(f"FILE_AST_{name}={rec.get('ast', 'AST_SKIPPED')}")
    lines.append(f"FILE_AST_TOTAL_COUNT={state['file_manager_total']}")
    lines.append("FINAL_MARKER=INSPECT_R2_5_3_REPORT_COMPLETE")

    seen = {}
    for ln in lines:
        if "=" in ln:
            k = ln.split("=", 1)[0]
            if k in CONTRACT_KEYS:
                seen[k] = seen.get(k, 0) + 1
    dups = {k: v for k, v in seen.items() if v != 1}
    missing = [k for k in CONTRACT_KEYS if k not in seen]
    lines.append(f"DETAIL_CONTRACT_DUPLICATES={json.dumps(dups)}")
    lines.append(f"DETAIL_CONTRACT_MISSING={json.dumps(missing)}")
    lines.append(f"DETAIL_CONTRACT_VERIFY_OK={len(dups)==0 and len(missing)==0}")

    section_def_count = len(SECTIONS)
    section_status_count = len([n for n in SECTION_NUMBERS if n in state["section"]])
    lines.append(f"DETAIL_SECTION_DEF_COUNT={section_def_count}")
    lines.append(f"DETAIL_SECTION_STATUS_COUNT={section_status_count}")
    lines.append(f"DETAIL_SECTION_COUNT_OK={section_def_count == section_status_count}")

    data = "\n".join(lines) + "\n"
    with open(REPORT_PATH, "w", encoding="utf-8", newline="\n") as f:
        f.write(data); f.flush(); os.fsync(f.fileno())

def run():
    for name, path in FILES.items():
        state["file_ast"][name] = inspect_file_ast(name, path)

    run_section("0", "Isolation setup", sect_0_isolation)
    run_section("1", "FileManager read", sect_1_read)
    run_section("6", "_build_ui AST", sect_6_build_ui)
    run_section("7", "process_document AST", sect_7_process_document)
    run_section("8", "FileManager AST", sect_8_file_manager)
    run_section("9", "C7_PARTIAL duplicates", sect_9_duplicates)

def main():
    code = 1
    try:
        run()
    except BaseException:
        state["runtime_error"] = True
        state["traceback_present"] = True
        detail("DETAIL_UNHANDLED_EXCEPTION=True")
        detail(traceback.format_exc())
    finally:
        safe_cleanup_test_root()
        try:
            write_final_summary()
            cleanup_ok = state["test_root_cleanup"] in ("REMOVED", "REMOVED_BY_CREATION", "NOT_PRESENT")
            internal_ok = (
                not state["runtime_error"]
                and not state["traceback_present"]
                and all(state["section"].get(n) == "OK" for n in SECTION_NUMBERS)
                and cleanup_ok
            )
            code = 0 if internal_ok else 1
        except Exception:
            sys.stderr.write("FATAL: report write failed\n")
            code = 90
    return code

if __name__ == "__main__":
    sys.exit(main())