# ============================================================
# apply_patch_db.ps1 — تطبيق PATCH على sqlite_manager.py
# ⚠️ تنفيذ مع مخاطرة — نسخة احتياطية + اختبار معزول
# ============================================================
$ErrorActionPreference = 'Stop'

$python = 'C:\Users\الموارد البشرية\AppData\Local\Python\bin\python.exe'
$proj   = 'F:\DocumentsApp'
$source = Join-Path $proj 'core\sqlite_manager.py'
$db     = Join-Path $proj 'database\app_data.db'
$wal    = "$db-wal"
$shm    = "$db-shm"
$stamp  = Get-Date -Format 'yyyyMMdd_HHmmss'
$backupDir = Join-Path $proj "backups\pre_attachments_$stamp"
$reportPath = Join-Path $env:TEMP "PATCH_DB_REPORT_$stamp.txt"

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)

$log = New-Object System.Text.StringBuilder
function Add-Line { param([string]$v) [void]$script:log.AppendLine($v); Write-Host $v }

function Fail {
    param([string]$msg)
    Add-Line "FAIL: $msg"
    [System.IO.File]::WriteAllText($reportPath, $log.ToString(), $utf8NoBom)
    Write-Host "[REPORT] $reportPath"
    exit 1
}

# ─── [0] التحقق من وجود الملفات ───
Add-Line "=== [0] PRE-FLIGHT ==="
if (-not (Test-Path -LiteralPath $source)) { Fail "source missing: $source" }
if (-not (Test-Path -LiteralPath $db)) { Fail "db missing: $db" }
Add-Line "SOURCE=$source"
Add-Line "DB=$db"

$shaBefore = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLower()
$dbShaBefore = (Get-FileHash -LiteralPath $db -Algorithm SHA256).Hash.ToLower()
Add-Line "SOURCE_SHA_BEFORE=$shaBefore"
Add-Line "DB_SHA_BEFORE=$dbShaBefore"

if ($shaBefore -ne '904e54a64b0edff312a93cedf7adad6da1707dd86027214dbc0275b6e811062f') {
    Fail "SOURCE_SHA mismatch with expected 904e54a6... (got $shaBefore)"
}
Add-Line "SOURCE_SHA_MATCHED_EXPECTED=True"

# ─── [1] نسخة احتياطية ───
Add-Line ""
Add-Line "=== [1] BACKUP ==="
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
Copy-Item -LiteralPath $source -Destination (Join-Path $backupDir 'sqlite_manager.py') -Force
Copy-Item -LiteralPath $db -Destination (Join-Path $backupDir 'app_data.db') -Force
if (Test-Path -LiteralPath $wal) { Copy-Item -LiteralPath $wal -Destination (Join-Path $backupDir 'app_data.db-wal') -Force }
if (Test-Path -LiteralPath $shm) { Copy-Item -LiteralPath $shm -Destination (Join-Path $backupDir 'app_data.db-shm') -Force }
Add-Line "BACKUP_DIR=$backupDir"
Add-Line "BACKUP_VERIFIED=$((Test-Path (Join-Path $backupDir 'sqlite_manager.py')) -and (Test-Path (Join-Path $backupDir 'app_data.db')))"

# ─── [2] كتابة النسخة المعدلة ───
Add-Line ""
Add-Line "=== [2] APPLY PATCH ==="

$newContent = @'
import sqlite3
import os
import threading
import datetime
import logging
import re
from contextlib import contextmanager

DB_PATH = os.path.join(os.path.dirname(os.path.dirname(__file__)), "database", "app_data.db")

EXPECTED_FKS = [
    ("documents", "external_id", "external_entities", "id", "SET NULL"),
    ("document_employees", "document_id", "documents", "id", "CASCADE"),
    ("document_employees", "employee_id", "employees", "id", "CASCADE"),
    ("document_links", "document_id", "documents", "id", "CASCADE"),
    ("attachments", "document_id", "documents", "id", "CASCADE"),
]

EXPECTED_ATTACHMENTS_COLUMNS = {
    "id", "document_id", "original_name", "stored_name",
    "stored_path", "file_type", "file_size", "checksum",
    "created_at", "is_deleted",
}

EXPECTED_ATTACHMENTS_INDEX = "idx_attachments_document_id"

logger = logging.getLogger(__name__)


class SQLiteManager:
    def __init__(self):
        os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
        self._lock = threading.RLock()
        self.conn = None
        self._explicit_transaction = False
        self._transaction_owner = None
        try:
            self.conn = sqlite3.connect(DB_PATH, check_same_thread=False, timeout=10)
            self.conn.row_factory = sqlite3.Row
            self._enable_foreign_keys()
            self._create_tables()
            self._create_attachments_table()
            self._migrate_schema()
            self._verify_schema()
            self._create_nocase_indexes()
        except Exception as e:
            if self.conn:
                try:
                    self.conn.close()
                except Exception:
                    pass
                finally:
                    self.conn = None
            raise RuntimeError(f"فشل تهيئة قاعدة البيانات: {e}")

    def _enable_foreign_keys(self):
        cursor = self.conn.cursor()
        cursor.execute("PRAGMA foreign_keys = ON;")
        cursor.execute("PRAGMA foreign_keys;")
        if cursor.fetchone()[0] != 1:
            raise RuntimeError("فشل تفعيل Foreign Keys في SQLite.")
        cursor.execute("PRAGMA journal_mode = WAL;")
        cursor.close()
        self.conn.commit()

    def _create_tables(self):
        cursor = self.conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS employees (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                folder_name TEXT UNIQUE,
                created_at TEXT
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS external_entities (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                folder_name TEXT UNIQUE,
                created_at TEXT
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS documents (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                document_number TEXT,
                subject TEXT NOT NULL,
                document_date TEXT,
                external_id INTEGER,
                notes TEXT,
                status TEXT DEFAULT 'unassigned',
                answering_doc_number TEXT,
                answered_at TEXT,
                created_at TEXT,
                updated_at TEXT,
                needs_reply INTEGER DEFAULT 0,
                keywords TEXT,
                folder_type TEXT,
                target_path TEXT,
                file_name TEXT,
                image_path TEXT,
                is_archived INTEGER DEFAULT 0,
                source_path TEXT,
                source_size INTEGER,
                source_mtime_ns INTEGER,
                FOREIGN KEY (external_id) REFERENCES external_entities(id) ON DELETE SET NULL
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS document_employees (
                document_id INTEGER NOT NULL,
                employee_id INTEGER NOT NULL,
                PRIMARY KEY (document_id, employee_id),
                FOREIGN KEY (document_id) REFERENCES documents(id) ON DELETE CASCADE,
                FOREIGN KEY (employee_id) REFERENCES employees(id) ON DELETE CASCADE
            )
        """)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS document_links (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                document_id INTEGER NOT NULL,
                linked_document_number TEXT,
                linked_document_year TEXT,
                FOREIGN KEY (document_id) REFERENCES documents(id) ON DELETE CASCADE
            )
        """)
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_status ON documents(status);")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_number ON documents(document_number);")
        cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_subject ON documents(subject);")
        cursor.close()
        self.conn.commit()

    def _create_attachments_table(self):
        cursor = self.conn.cursor()
        try:
            cursor.execute("""
                CREATE TABLE IF NOT EXISTS attachments (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    document_id INTEGER NOT NULL,
                    original_name TEXT NOT NULL,
                    stored_name TEXT NOT NULL,
                    stored_path TEXT NOT NULL,
                    file_type TEXT,
                    file_size INTEGER,
                    checksum TEXT,
                    created_at TEXT,
                    is_deleted INTEGER NOT NULL DEFAULT 0
                        CHECK (is_deleted IN (0, 1)),
                    FOREIGN KEY (document_id)
                        REFERENCES documents(id) ON DELETE CASCADE
                )
            """)
            cursor.execute(
                "CREATE INDEX IF NOT EXISTS idx_attachments_document_id "
                "ON attachments(document_id);"
            )
            self.conn.commit()
        except Exception:
            self.conn.rollback()
            raise
        finally:
            cursor.close()

    def _migrate_schema(self):
        """إضافة الأعمدة الجديدة إذا لم تكن موجودة (للجداول القديمة)."""
        cursor = self.conn.cursor()
        try:
            cursor.execute("PRAGMA table_info(documents);")
            existing_columns = {row['name'] for row in cursor.fetchall()}

            new_columns = [
                ("source_path", "TEXT"),
                ("source_size", "INTEGER"),
                ("source_mtime_ns", "INTEGER"),
            ]

            added = []
            for col_name, col_type in new_columns:
                if col_name not in existing_columns:
                    cursor.execute(f"ALTER TABLE documents ADD COLUMN {col_name} {col_type};")
                    added.append(col_name)

            if added:
                self.conn.commit()
                logger.info(f"Migration: Added columns {added} to documents.")
            else:
                logger.info("Migration: No columns to add (already up to date).")
        except Exception as e:
            self.conn.rollback()
            logger.error(f"Migration failed: {e}")
            raise
        finally:
            cursor.close()

    def _verify_schema(self):
        cursor = self.conn.cursor()
        for src_table, src_col, target_table, target_col, on_delete in EXPECTED_FKS:
            cursor.execute(f"PRAGMA foreign_key_list({src_table});")
            fks = cursor.fetchall()
            found = False
            for fk in fks:
                if fk[2] == target_table and fk[3] == src_col and fk[4] == target_col and fk[6] == on_delete:
                    found = True
                    break
            if not found:
                cursor.close()
                raise RuntimeError(f"العلاقة مفقودة: {src_table}.{src_col} -> {target_table}.{target_col}")
        cursor.close()
        cursor = self.conn.cursor()
        cursor.execute("PRAGMA table_info(document_employees);")
        cols = {row[1]: row for row in cursor.fetchall()}
        cursor.close()
        if not cols["document_id"][3] or not cols["employee_id"][3]:
            raise RuntimeError("حقول document_id و employee_id يجب أن تكون NOT NULL.")
        self._verify_attachments_schema()

    def _verify_attachments_schema(self):
        cursor = self.conn.cursor()
        try:
            cursor.execute("PRAGMA table_info(attachments);")
            rows = cursor.fetchall()
            if not rows:
                raise RuntimeError("جدول attachments غير موجود.")
            by_name = {row[1]: row for row in rows}
            missing = EXPECTED_ATTACHMENTS_COLUMNS - set(by_name.keys())
            if missing:
                raise RuntimeError(f"أعمدة مفقودة في attachments: {','.join(sorted(missing))}")
            if by_name["id"][5] != 1:
                raise RuntimeError("attachments.id ليس PRIMARY KEY.")
            if by_name["document_id"][3] != 1:
                raise RuntimeError("attachments.document_id يجب أن يكون NOT NULL.")
            is_del = by_name["is_deleted"]
            if is_del[2].upper() != "INTEGER":
                raise RuntimeError(f"attachments.is_deleted نوعه {is_del[2]} لا INTEGER.")
            if is_del[3] != 1:
                raise RuntimeError("attachments.is_deleted يجب أن يكون NOT NULL.")
            if is_del[4] is None or str(is_del[4]).strip() != "0":
                raise RuntimeError(f"attachments.is_deleted DEFAULT غير صحيح: {is_del[4]!r}")
            cursor.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='attachments'")
            row = cursor.fetchone()
            if not row or not row[0]:
                raise RuntimeError("تعريف جدول attachments غير موجود في sqlite_master.")
            table_sql = row[0]
            if not re.search(
                r"CHECK\s*\(\s*is_deleted\s+IN\s*\(\s*0\s*,\s*1\s*\)\s*\)",
                table_sql,
                re.IGNORECASE,
            ):
                raise RuntimeError("attachments.is_deleted يفتقد قيد CHECK (is_deleted IN (0, 1)).")
            cursor.execute("PRAGMA index_list(attachments);")
            idxs = cursor.fetchall()
            found_idx = False
            for idx in idxs:
                idx_name = idx[1]
                safe_name = idx_name.replace("'", "''")
                cursor.execute(f"PRAGMA index_info('{safe_name}');")
                cols = [r[2] for r in cursor.fetchall()]
                if idx_name == EXPECTED_ATTACHMENTS_INDEX and cols == ["document_id"]:
                    found_idx = True
                    break
            if not found_idx:
                raise RuntimeError(f"فهرس {EXPECTED_ATTACHMENTS_INDEX} مفقود أو لا يغطي document_id وحده.")
        finally:
            cursor.close()

    def _create_nocase_indexes(self):
        cursor = self.conn.cursor()
        for table in ("employees", "external_entities"):
            cursor.execute(f"SELECT folder_name FROM {table}")
            names = [row[0] for row in cursor.fetchall()]
            seen = {}
            for name in names:
                if name is None:
                    continue
                lower = name.lower()
                if lower in seen:
                    raise RuntimeError(f"تعارض في جدول {table}: '{name}' و '{seen[lower]}' يتطابقان.")
                seen[lower] = name
        self.conn.execute("BEGIN IMMEDIATE")
        try:
            for table in ("employees", "external_entities"):
                cursor.execute(f"CREATE UNIQUE INDEX IF NOT EXISTS idx_{table}_folder_nocase ON {table}(folder_name COLLATE NOCASE);")
            cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_status ON documents(status);")
            cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_number ON documents(document_number);")
            cursor.execute("CREATE INDEX IF NOT EXISTS idx_docs_subject ON documents(subject);")
            self.conn.commit()
        except Exception:
            self.conn.rollback()
            raise
        finally:
            cursor.close()

    @contextmanager
    def transaction(self):
        with self._lock:
            if self._explicit_transaction:
                raise RuntimeError("توجد معاملة صريحة مفتوحة مسبقاً.")
            self.conn.execute("BEGIN IMMEDIATE")
            self._explicit_transaction = True
            self._transaction_owner = threading.get_ident()
            try:
                yield
                try:
                    self.conn.commit()
                except Exception as e:
                    logger.error(f"Commit failed: {e}. Rolling back...")
                    self._rollback_internal()
                    raise
                finally:
                    self._explicit_transaction = False
                    self._transaction_owner = None
            except Exception:
                if self._explicit_transaction:
                    self._rollback_internal()
                raise

    def _rollback_internal(self):
        try:
            self.conn.rollback()
        except Exception as rb_err:
            logger.error(f"Rollback failed: {rb_err}")
        finally:
            self._explicit_transaction = False
            self._transaction_owner = None

    def _check_transaction_ownership(self):
        if self._explicit_transaction and self._transaction_owner != threading.get_ident():
            raise RuntimeError("هذه العملية تحاول استخدام اتصال في معاملة يملكها خيط آخر.")

    def execute(self, query, params=()):
        self._check_transaction_ownership()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute(query, params)
                if not self._explicit_transaction:
                    self.conn.commit()
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def fetch_all(self, query, params=()):
        self._check_transaction_ownership()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute(query, params)
                return cursor.fetchall()
            finally:
                cursor.close()

    def fetch_one(self, query, params=()):
        self._check_transaction_ownership()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute(query, params)
                return cursor.fetchone()
            finally:
                cursor.close()

    def integrity_check(self):
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute("PRAGMA integrity_check;")
                return cursor.fetchone()[0]
            finally:
                cursor.close()

    def close(self):
        with self._lock:
            if self.conn is not None:
                try:
                    self.conn.close()
                except sqlite3.Error:
                    pass
                finally:
                    self.conn = None

    def get_employees(self):
        self._check_transaction_ownership()
        rows = self.fetch_all("SELECT id, name, folder_name, created_at FROM employees ORDER BY name")
        return [dict(row) for row in rows]

    def add_employee(self, name, folder_name):
        self._check_transaction_ownership()
        if not isinstance(name, str) or not name.strip():
            raise ValueError("اسم الموظف غير صالح.")
        if not isinstance(folder_name, str) or not folder_name.strip():
            raise ValueError("اسم المجلد غير صالح.")
        name = name.strip()
        folder_name = folder_name.strip()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute("SELECT 1 FROM employees WHERE folder_name = ? COLLATE NOCASE", (folder_name,))
                if cursor.fetchone():
                    raise ValueError(f"اسم المجلد '{folder_name}' مستخدم بالفعل لموظف آخر.")
                created_at = datetime.datetime.now().isoformat()
                try:
                    cursor.execute(
                        "INSERT INTO employees (name, folder_name, created_at) VALUES (?, ?, ?)",
                        (name, folder_name, created_at)
                    )
                    if not self._explicit_transaction:
                        self.conn.commit()
                except sqlite3.IntegrityError as e:
                    if not self._explicit_transaction:
                        self.conn.rollback()
                    raise ValueError(f"اسم المجلد '{folder_name}' مستخدم بالفعل (قيد UNIQUE).") from e
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def update_employee(self, emp_id, name, folder_name=None):
        self._check_transaction_ownership()
        if folder_name is not None:
            raise ValueError("تعديل اسم المجلد غير مسموح به.")
        if not isinstance(name, str) or not name.strip():
            raise ValueError("اسم الموظف غير صالح.")
        name = name.strip()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute("UPDATE employees SET name = ? WHERE id = ?", (name, emp_id))
                if cursor.rowcount == 0:
                    raise ValueError(f"الموظف ذو المعرف {emp_id} غير موجود.")
                if not self._explicit_transaction:
                    self.conn.commit()
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def delete_employee(self, emp_id):
        self._check_transaction_ownership()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                if not self._explicit_transaction:
                    cursor.execute("BEGIN IMMEDIATE")
                cursor.execute("SELECT 1 FROM document_employees WHERE employee_id = ? LIMIT 1", (emp_id,))
                if cursor.fetchone():
                    raise ValueError("لا يمكن حذف الموظف لارتباطه بوثائق.")
                cursor.execute("DELETE FROM employees WHERE id = ?", (emp_id,))
                if cursor.rowcount == 0:
                    raise ValueError(f"الموظف ذو المعرف {emp_id} غير موجود.")
                if not self._explicit_transaction:
                    self.conn.commit()
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def get_entities(self):
        self._check_transaction_ownership()
        rows = self.fetch_all("SELECT id, name, folder_name, created_at FROM external_entities ORDER BY name")
        return [dict(row) for row in rows]

    def add_entity(self, name, folder_name):
        self._check_transaction_ownership()
        if not isinstance(name, str) or not name.strip():
            raise ValueError("اسم الجهة غير صالح.")
        if not isinstance(folder_name, str) or not folder_name.strip():
            raise ValueError("اسم المجلد غير صالح.")
        name = name.strip()
        folder_name = folder_name.strip()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute("SELECT 1 FROM external_entities WHERE folder_name = ? COLLATE NOCASE", (folder_name,))
                if cursor.fetchone():
                    raise ValueError(f"اسم المجلد '{folder_name}' مستخدم بالفعل لجهة أخرى.")
                created_at = datetime.datetime.now().isoformat()
                try:
                    cursor.execute(
                        "INSERT INTO external_entities (name, folder_name, created_at) VALUES (?, ?, ?)",
                        (name, folder_name, created_at)
                    )
                    if not self._explicit_transaction:
                        self.conn.commit()
                except sqlite3.IntegrityError as e:
                    if not self._explicit_transaction:
                        self.conn.rollback()
                    raise ValueError(f"اسم المجلد '{folder_name}' مستخدم بالفعل (قيد UNIQUE).") from e
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def update_entity(self, ent_id, name, folder_name=None):
        self._check_transaction_ownership()
        if folder_name is not None:
            raise ValueError("تعديل اسم المجلد غير مسموح به.")
        if not isinstance(name, str) or not name.strip():
            raise ValueError("اسم الجهة غير صالح.")
        name = name.strip()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                cursor.execute("UPDATE external_entities SET name = ? WHERE id = ?", (name, ent_id))
                if cursor.rowcount == 0:
                    raise ValueError(f"الجهة ذات المعرف {ent_id} غير موجودة.")
                if not self._explicit_transaction:
                    self.conn.commit()
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def delete_entity(self, ent_id):
        self._check_transaction_ownership()
        with self._lock:
            cursor = self.conn.cursor()
            try:
                if not self._explicit_transaction:
                    cursor.execute("BEGIN IMMEDIATE")
                cursor.execute("SELECT 1 FROM documents WHERE external_id = ? LIMIT 1", (ent_id,))
                if cursor.fetchone():
                    raise ValueError("لا يمكن حذف الجهة لارتباطها بوثائق.")
                cursor.execute("DELETE FROM external_entities WHERE id = ?", (ent_id,))
                if cursor.rowcount == 0:
                    raise ValueError(f"الجهة ذات المعرف {ent_id} غير موجودة.")
                if not self._explicit_transaction:
                    self.conn.commit()
            except Exception:
                if not self._explicit_transaction:
                    self.conn.rollback()
                raise
            finally:
                cursor.close()

    def check_folder_conflict_nocase(self, table, folder_name):
        if table not in ("employees", "external_entities"):
            raise ValueError("جدول غير مسموح.")
        row = self.fetch_one(f"SELECT 1 FROM {table} WHERE folder_name = ? COLLATE NOCASE", (folder_name,))
        return row is not None

    def insert_employee_in_transaction(self, name, folder_name):
        if not self._explicit_transaction:
            raise RuntimeError("يجب بدء معاملة صريحة أولاً.")
        created_at = datetime.datetime.now().isoformat()
        self.execute(
            "INSERT INTO employees (name, folder_name, created_at) VALUES (?, ?, ?)",
            (name, folder_name, created_at)
        )

    def insert_entity_in_transaction(self, name, folder_name):
        if not self._explicit_transaction:
            raise RuntimeError("يجب بدء معاملة صريحة أولاً.")
        created_at = datetime.datetime.now().isoformat()
        self.execute(
            "INSERT INTO external_entities (name, folder_name, created_at) VALUES (?, ?, ?)",
            (name, folder_name, created_at)
        )
'@

$newContent = $newContent.TrimStart("`r", "`n")
[System.IO.File]::WriteAllText($source, $newContent, $utf8NoBom)
$shaAfter = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLower()
Add-Line "SOURCE_SHA_AFTER=$shaAfter"
Add-Line "PATCH_APPLIED=True"

# ─── [3] py_compile ───
Add-Line ""
Add-Line "=== [3] PY_COMPILE ==="
$pyCheck = Join-Path $env:TEMP "pycheck_$stamp.py"
$pyCode = @'
import py_compile, sys
try:
    py_compile.compile(sys.argv[1], doraise=True)
    print("PY_COMPILE=OK")
except py_compile.PyCompileError as e:
    print(f"PY_COMPILE=FAIL: {e}")
    sys.exit(1)
'@
[System.IO.File]::WriteAllText($pyCheck, $pyCode, $utf8NoBom)
& $python $pyCheck $source 2>&1 | ForEach-Object { Add-Line "  $_" }
if ($LASTEXITCODE -ne 0) {
    Add-Line "FATAL: py_compile failed — restoring backup"
    Copy-Item -LiteralPath (Join-Path $backupDir 'sqlite_manager.py') -Destination $source -Force
    Fail "py_compile failed — backup restored"
}
Remove-Item -LiteralPath $pyCheck -Force -ErrorAction SilentlyContinue

# ─── [4] اختبار معزول ───
Add-Line ""
Add-Line "=== [4] ISOLATED TEST ==="
$testDb = Join-Path $env:TEMP "test_attachments_$stamp.db"
Copy-Item -LiteralPath $db -Destination $testDb -Force
Add-Line "TEST_DB=$testDb"

$testPy = Join-Path $env:TEMP "test_attachments_$stamp.py"
$testCode = @'
import sys, os, sqlite3
sys.path.insert(0, r"F:\DocumentsApp")
sys.dont_write_bytecode = True

test_db = sys.argv[1]
os.environ["DOCUMENTSAPP_TEST_DB"] = test_db

# استيراد SQLiteManager مع تجاوز DB_PATH
import core.sqlite_manager as sm
sm.DB_PATH = test_db

results = []
def check(name, cond, detail=""):
    results.append((name, bool(cond), detail))

# 1) إنشاء SQLiteManager
try:
    mgr = sm.SQLiteManager()
    check("T1_CREATE_MANAGER", True)
except Exception as e:
    check("T1_CREATE_MANAGER", False, str(e))
    print("RESULTS:", results)
    sys.exit(1)

# 2) جدول attachments موجود
try:
    rows = mgr.fetch_all("SELECT name FROM sqlite_master WHERE type='table' AND name='attachments'")
    check("T2_TABLE_EXISTS", len(rows) == 1)
except Exception as e:
    check("T2_TABLE_EXISTS", False, str(e))

# 3) إعادة تهيئة — لا تكرار
try:
    mgr2 = sm.SQLiteManager()
    rows = mgr2.fetch_all("SELECT COUNT(*) as n FROM attachments")
    check("T3_REINIT_OK", True)
    check("T3_REINIT_EMPTY", rows[0]['n'] == 0)
    mgr2.close()
except Exception as e:
    check("T3_REINIT_OK", False, str(e))

# 4) INSERT + SELECT
try:
    mgr.execute(
        "INSERT INTO attachments (document_id, original_name, stored_name, stored_path, file_type, file_size, checksum, created_at) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        (999999, "test.pdf", "abc123.pdf", "Archive/test.pdf", "pdf", 1024, "sha256abc", "2026-01-01T00:00:00")
    )
    rows = mgr.fetch_all("SELECT * FROM attachments WHERE document_id = 999999")
    check("T4_INSERT_SELECT", len(rows) == 1)
    check("T4_IS_DELETED_DEFAULT_0", rows[0]['is_deleted'] == 0)
except Exception as e:
    check("T4_INSERT_SELECT", False, str(e))

# 5) is_deleted = 1 — لا يظهر في SELECT WHERE is_deleted = 0
try:
    mgr.execute("UPDATE attachments SET is_deleted = 1 WHERE document_id = 999999")
    rows = mgr.fetch_all("SELECT * FROM attachments WHERE document_id = 999999 AND is_deleted = 0")
    check("T5_SOFT_DELETE_EXCLUDED", len(rows) == 0)
except Exception as e:
    check("T5_SOFT_DELETE_EXCLUDED", False, str(e))

# 6) is_deleted = 2 — يجب أن يفشل (CHECK)
try:
    mgr.execute("UPDATE attachments SET is_deleted = 2 WHERE document_id = 999999")
    check("T6_CHECK_CONSTRAINT", False, "expected IntegrityError")
except sqlite3.IntegrityError:
    check("T6_CHECK_CONSTRAINT", True)
except Exception as e:
    check("T6_CHECK_CONSTRAINT", False, f"unexpected: {e}")

# 7) ON DELETE CASCADE
try:
    mgr.execute(
        "INSERT INTO documents (subject, status) VALUES ('test_doc', 'unprocessed')"
    )
    doc_id = mgr.fetch_one("SELECT last_insert_rowid() as id")['id']
    mgr.execute(
        "INSERT INTO attachments (document_id, original_name, stored_name, stored_path) "
        "VALUES (?, ?, ?, ?)",
        (doc_id, "cascade.pdf", "c.pdf", "Archive/c.pdf")
    )
    before = mgr.fetch_all("SELECT COUNT(*) as n FROM attachments WHERE document_id = ?", (doc_id,))[0]['n']
    mgr.execute("DELETE FROM documents WHERE id = ?", (doc_id,))
    after = mgr.fetch_all("SELECT COUNT(*) as n FROM attachments WHERE document_id = ?", (doc_id,))[0]['n']
    check("T7_CASCADE", before == 1 and after == 0)
except Exception as e:
    check("T7_CASCADE", False, str(e))

# 8) PRAGMA checks
try:
    fk = mgr.fetch_all("PRAGMA foreign_key_check")
    check("T8_FK_CHECK", len(fk) == 0)
    integrity = mgr.fetch_one("PRAGMA integrity_check")[0]
    check("T8_INTEGRITY_CHECK", integrity == "ok")
except Exception as e:
    check("T8_PRAGMA", False, str(e))

mgr.close()

# طباعة النتائج
for name, ok, detail in results:
    status = "PASS" if ok else "FAIL"
    print(f"{name}={status}" + (f" ({detail})" if detail else ""))

failed = [r for r in results if not r[1]]
if failed:
    print(f"TOTAL_FAILED={len(failed)}")
    sys.exit(1)
else:
    print("TOTAL_PASSED=" + str(len(results)))
    sys.exit(0)
'@
[System.IO.File]::WriteAllText($testPy, $testCode, $utf8NoBom)

& $python $testPy $testDb 2>&1 | ForEach-Object { Add-Line "  $_" }
$testExit = $LASTEXITCODE
Add-Line "TEST_EXIT=$testExit"

# ─── [5] تنظيف ───
Add-Line ""
Add-Line "=== [5] CLEANUP ==="
Remove-Item -LiteralPath $testDb -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $testPy -Force -ErrorAction SilentlyContinue
Add-Line "TEST_DB_REMOVED=True"

# ─── [6] DB SHA after (لم يتغير — لم نلمس app_data.db) ───
$dbShaAfter = (Get-FileHash -LiteralPath $db -Algorithm SHA256).Hash.ToLower()
Add-Line "DB_SHA_AFTER=$dbShaAfter"
Add-Line "DB_UNCHANGED=$($dbShaBefore -eq $dbShaAfter)"

# ─── [7] القرار ───
Add-Line ""
Add-Line "=== [7] FINAL DECISION ==="
if ($testExit -eq 0 -and $dbShaBefore -eq $dbShaAfter) {
    Add-Line "PATCH_DB_STATUS=SUCCESS"
    Add-Line "SOURCE_SHA_BEFORE=$shaBefore"
    Add-Line "SOURCE_SHA_AFTER=$shaAfter"
    Add-Line "BACKUP_DIR=$backupDir"
    Add-Line "REPORT_PATH=$reportPath"
} else {
    Add-Line "PATCH_DB_STATUS=FAILED"
    Add-Line "RESTORE_FROM=$backupDir"
    Copy-Item -LiteralPath (Join-Path $backupDir 'sqlite_manager.py') -Destination $source -Force
    Add-Line "RESTORED=True"
}

[System.IO.File]::WriteAllText($reportPath, $log.ToString(), $utf8NoBom)
Write-Host ""
Write-Host "[REPORT] $reportPath"
Write-Host "[STATUS] $(if ($testExit -eq 0) { 'SUCCESS' } else { 'FAILED' })"

if ($testExit -ne 0) { exit 1 }
exit 0