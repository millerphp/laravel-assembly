<?php
/*
 * The database oracle. Runs the tests/db cases against real SQLite (PDO) and
 * real illuminate/database, and writes the golden outputs our binary must
 * reproduce byte for byte (tests/db/run.sh compares them).
 *
 *   php tests/db/oracle/run.php                 all modes, all cases → tests/db/expected/
 *   php tests/db/oracle/run.php sql             all sql cases
 *   php tests/db/oracle/run.php sql basic       one case: print it (writes nothing)
 *   php tests/db/oracle/run.php tinker arith    one case: print it (writes nothing)
 *   php tests/db/oracle/run.php dump st_types   one fixture's b-tree dump (writes nothing)
 *
 * Modes
 *   sql <case>     tests/db/sql/<case>.sql on a fresh copy of the fixture DB,
 *                  through PDO sqlite. One line per statement:
 *                    a statement that returns columns → json_encode(fetchAll(FETCH_ASSOC))
 *                    any other statement → {"changes":N,"last_insert_id":"…"}
 *                      (PDOStatement::rowCount(), PDO::lastInsertId())
 *                    a failing statement → {"error":"<PDOException message>"}
 *                  Our side: `laravel db:sql <file>` prints the same lines.
 *                  → expected/sql-<case>.txt
 *   tinker <case>  tests/db/cases/<case>.php: each line is one PHP expression
 *                  statement, evaluated with a Capsule over a fresh copy of the
 *                  fixture DB and Carbon::setTestNow(TEST_NOW). One line per
 *                  expression: json_encode(result) (default flags; `false` when
 *                  encoding fails prints nothing), or "ERROR <class>: <message>".
 *                  Lines don't share variables (each is a fresh scope); the DB
 *                  does persist across the lines of a case.
 *                  Our side: `laravel tinker --execute=<line>` per line.
 *                  → expected/tinker-<case>.txt
 *   dump <fixture> every b-tree of fixtures/build/<fixture>.sqlite, read through
 *                  PDO (the D2 storage oracle). Our side: `laravel db:dump --all
 *                  <file>`, which walks the file's b-trees itself. One JSON line
 *                  per b-tree entry, in sqlite_schema (rowid) order, starting
 *                  with sqlite_schema itself:
 *                    rowid table     {"table":"t","rowid":N,"values":[...]}
 *                                    SELECT rowid, <cols> ORDER BY rowid; an
 *                                    INTEGER PRIMARY KEY (rowid alias) is
 *                                    stored as NULL in the record, so it is null
 *                    WITHOUT ROWID   {"table":"t","values":[...]} — the columns in
 *                                    record order (PRAGMA index_xinfo of the
 *                                    table's pk index: key columns, then the
 *                                    rest), ORDER BY the key columns with their
 *                                    collations and DESC flags
 *                    index           {"index":"i","key":[...]} — the record
 *                                    columns of PRAGMA index_xinfo (indexed
 *                                    columns, then rowid / the pk columns),
 *                                    ORDER BY all of them with their collations
 *                                    and DESC flags: exactly the b-tree order
 *                  Values: int, float (json_encode; ±INF as {"float":"INF"} /
 *                  {"float":"-INF"}), string, null, blob as {"blob":"<hex>"}.
 *                  Views/triggers (rootpage 0) have no b-tree. Fixtures named
 *                  bad_* are error cases, not dumped. Expression and partial
 *                  indexes are not supported by this oracle (it throws).
 *                  The dump shows *stored* values: a REAL-affinity column whose
 *                  value is integral is stored as an integer, so fixtures keep
 *                  REAL columns fractional (affinity is applied by D3, not here).
 *                  → expected/dump-<fixture>.txt
 *
 * Case file rules (tests/db/run.sh follows the same ones):
 *   - skipped lines: blank, `<?php`, and lines starting with `//`, `#` or `--`
 *   - a `// fixture: <name>` / `-- fixture: <name>` line picks
 *     tests/db/fixtures/<name>.sql (built to fixtures/build/<name>.sqlite);
 *     the default is `blog`
 *   - sql files are split into statements at `;` outside quotes, comments
 *     and CREATE TRIGGER … END bodies; comment-only statements are dropped
 *
 * Environment: UTC, TEST_NOW (default below; run.sh exports the same).
 */

use Carbon\Carbon;
use Illuminate\Database\Capsule\Manager as Capsule;

require __DIR__.'/vendor/autoload.php';

const DEFAULT_TEST_NOW = '2025-01-15 10:30:00';
const DB_ROOT = __DIR__.'/..';

date_default_timezone_set('UTC');
ini_set('precision', '14');
ini_set('serialize_precision', '-1');
error_reporting(E_ALL);

if (!class_exists('DB')) {
    class_alias(Capsule::class, 'DB');
}

function build_fixtures(): void
{
    passthru(escapeshellarg(DB_ROOT.'/fixtures/build.sh'), $rc);
    if ($rc !== 0) {
        fwrite(STDERR, "fixture build failed\n");
        exit(1);
    }
}

function fixture_for(string $file): string
{
    $name = 'blog';
    foreach (file($file) as $line) {
        if (preg_match('~^\s*(?://|--)\s*fixture:\s*([A-Za-z0-9_-]+)~', $line, $m)) {
            $name = $m[1];
            break;
        }
    }
    $db = DB_ROOT."/fixtures/build/$name.sqlite";
    if (!is_file($db)) {
        fwrite(STDERR, "no fixture $db\n");
        exit(1);
    }
    return $db;
}

function fresh_copy(string $db): string
{
    $tmp = tempnam(sys_get_temp_dir(), 'dboracle');
    copy($db, $tmp);
    register_shutdown_function(fn () => @unlink($tmp));
    return $tmp;
}

/** Split SQL text into statements (see the header for the rules). */
function split_sql(string $sql): array
{
    $out = [];
    $cur = '';
    $words = [];        // significant words of the current statement
    $n = strlen($sql);
    for ($i = 0; $i < $n; $i++) {
        $c = $sql[$i];
        if ($c === '-' && ($sql[$i + 1] ?? '') === '-') {             // -- comment
            $j = strpos($sql, "\n", $i);
            $j = $j === false ? $n : $j;
            $cur .= substr($sql, $i, $j - $i);
            $i = $j - 1;
            continue;
        }
        if ($c === '/' && ($sql[$i + 1] ?? '') === '*') {             // /* comment */
            $j = strpos($sql, '*/', $i + 2);
            $j = $j === false ? $n : $j + 2;
            $cur .= substr($sql, $i, $j - $i);
            $i = $j - 1;
            continue;
        }
        if ($c === "'" || $c === '"' || $c === '`' || $c === '[') {   // quoted
            $close = $c === '[' ? ']' : $c;
            $j = $i + 1;
            while ($j < $n) {
                if ($sql[$j] === $close) {
                    if ($close !== ']' && ($sql[$j + 1] ?? '') === $close) {
                        $j += 2;
                        continue;
                    }
                    break;
                }
                $j++;
            }
            $cur .= substr($sql, $i, $j - $i + 1);
            $words[] = '?';
            $i = $j;
            continue;
        }
        if (ctype_alpha($c) || $c === '_') {
            $j = $i;
            while ($j < $n && (ctype_alnum($sql[$j]) || $sql[$j] === '_' || $sql[$j] === '$')) {
                $j++;
            }
            $w = substr($sql, $i, $j - $i);
            $cur .= $w;
            $words[] = strtoupper($w);
            $i = $j - 1;
            continue;
        }
        if ($c === ';') {
            $isTrigger = ($words[0] ?? '') === 'CREATE'
                && (($words[1] ?? '') === 'TRIGGER'
                    || (in_array($words[1] ?? '', ['TEMP', 'TEMPORARY'], true) && ($words[2] ?? '') === 'TRIGGER'));
            if ($isTrigger && end($words) !== 'END') {
                $cur .= $c;
                $words[] = ';';
                continue;
            }
            $out[] = $cur;
            $cur = '';
            $words = [];
            continue;
        }
        $cur .= $c;
        if (!ctype_space($c)) {
            $words[] = $c;
        }
    }
    $out[] = $cur;
    // drop statements that are only whitespace and comments
    return array_values(array_filter(array_map('trim', $out), function ($s) {
        $s = preg_replace('~--[^\n]*|/\*.*?\*/~s', '', $s);
        return trim($s) !== '';
    }));
}

/** The expression lines of a tinker case file. */
function case_lines(string $file): array
{
    $lines = [];
    foreach (file($file, FILE_IGNORE_NEW_LINES) as $line) {
        $t = trim($line);
        if ($t === '' || str_starts_with($t, '<?php') || str_starts_with($t, '//')
            || str_starts_with($t, '#') || str_starts_with($t, '--')) {
            continue;
        }
        $lines[] = $t;
    }
    return $lines;
}

function run_sql(string $case): string
{
    $file = DB_ROOT."/sql/$case.sql";
    $db = fresh_copy(fixture_for($file));
    $pdo = new PDO('sqlite:'.$db, null, null, [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
    $out = '';
    foreach (split_sql(file_get_contents($file)) as $stmt) {
        try {
            $st = $pdo->prepare($stmt);
            $st->execute();
            if ($st->columnCount() > 0) {
                $line = json_encode($st->fetchAll(PDO::FETCH_ASSOC));
            } else {
                $line = json_encode(['changes' => $st->rowCount(), 'last_insert_id' => $pdo->lastInsertId()]);
            }
            $st->closeCursor();
        } catch (PDOException $e) {
            $line = json_encode(['error' => $e->getMessage()]);
        }
        $out .= ($line === false ? '' : $line)."\n";
    }
    unset($st, $pdo);
    // `-- check: state` cases end with the final database, as the sqlite3 CLI
    // dumps it (tests/db/run.sh appends the same for our file)
    if (preg_match('~^--\s*check:\s*state~m', file_get_contents($file))) {
        $out .= "--- state\n".db_state($db);
    }
    return $out;
}

/** `.dump`, user_version and integrity_check of a database file (sqlite3 CLI). */
function db_state(string $db): string
{
    $sq = getenv('SQLITE3') ?: trim((string) shell_exec('command -v sqlite3 2>/dev/null'));
    if ($sq === '') {
        $sq = getenv('HOME').'/Android/platform-tools/sqlite3';
    }
    return (string) shell_exec(escapeshellarg($sq).' -batch '.escapeshellarg($db)
        ." .dump 'PRAGMA user_version' 'PRAGMA integrity_check' 2>&1");
}

function run_tinker(string $case): string
{
    $file = DB_ROOT."/cases/$case.php";
    $db = fresh_copy(fixture_for($file));
    $capsule = new Capsule();
    $capsule->addConnection(['driver' => 'sqlite', 'database' => $db, 'prefix' => '']);
    $capsule->setAsGlobal();
    $capsule->bootEloquent();
    Carbon::setTestNow(Carbon::parse(getenv('TEST_NOW') ?: DEFAULT_TEST_NOW, 'UTC'));
    $out = '';
    foreach (case_lines($file) as $line) {
        $expr = rtrim($line, " \t;");
        try {
            $value = (static function () use ($expr) {
                return eval("return $expr;");
            })();
            $json = json_encode($value);
            $out .= ($json === false ? '' : $json)."\n";
        } catch (Throwable $e) {
            $out .= 'ERROR '.get_class($e).': '.$e->getMessage()."\n";
        }
    }
    $capsule->getDatabaseManager()->disconnect();
    return $out;
}

/** A SQL identifier, double-quoted. */
function qi(string $name): string
{
    return '"'.str_replace('"', '""', $name).'"';
}

/** One stored value, as the dump prints it (see the header). */
function dump_value(mixed $v, string $type): mixed
{
    switch ($type) {
        case 'blob':
            return ['blob' => bin2hex($v)];
        case 'real':
            $v = (float) $v;
            if (is_infinite($v)) {
                return ['float' => $v > 0 ? 'INF' : '-INF'];
            }
            return $v;
        case 'integer':
            return (int) $v;
        case 'null':
            return null;
        default:
            return (string) $v;
    }
}

/**
 * Rows of SELECT <exprs> as dump values: every expression is selected
 * together with its typeof().
 */
function dump_rows(PDO $pdo, array $exprs, string $from): array
{
    $sel = [];
    foreach ($exprs as $e) {
        $sel[] = $e;
        $sel[] = "typeof($e)";
    }
    $rows = [];
    foreach ($pdo->query('SELECT '.implode(', ', $sel).' '.$from)->fetchAll(PDO::FETCH_NUM) as $r) {
        $vals = [];
        for ($i = 0; $i < count($r); $i += 2) {
            $vals[] = dump_value($r[$i], $r[$i + 1]);
        }
        $rows[] = $vals;
    }
    return $rows;
}

/** ORDER BY terms and the selected expressions for PRAGMA index_xinfo rows. */
function xinfo_order(array $xinfo): array
{
    $cols = [];
    $order = [];
    foreach ($xinfo as $x) {
        if ((int) $x['cid'] === -2) {
            throw new RuntimeException('dump oracle: expression indexes are not supported');
        }
        $c = (int) $x['cid'] === -1 ? 'rowid' : qi($x['name']);
        $cols[] = $c;
        $order[] = $c.' COLLATE '.$x['coll'].($x['desc'] ? ' DESC' : '');
    }
    return [$cols, $order];
}

function dump_db(string $db): string
{
    $pdo = new PDO('sqlite:'.$db, null, null, [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
    $out = '';
    $line = function (array $a) use (&$out) {
        $out .= json_encode($a)."\n";
    };
    $schema = $pdo->query('SELECT rowid, type, name, tbl_name, rootpage, sql FROM sqlite_schema ORDER BY rowid')
        ->fetchAll(PDO::FETCH_ASSOC);
    foreach (dump_rows($pdo, ['rowid', 'type', 'name', 'tbl_name', 'rootpage', 'sql'], 'FROM sqlite_schema ORDER BY rowid') as $r) {
        $line(['table' => 'sqlite_schema', 'rowid' => array_shift($r), 'values' => $r]);
    }
    foreach ($schema as $s) {
        if ((int) $s['rootpage'] === 0) {
            continue;
        }
        $name = $s['name'];
        if ($s['type'] === 'index') {
            if ($s['sql'] !== null && preg_match('/\bWHERE\b/i', $s['sql'])) {
                throw new RuntimeException('dump oracle: partial indexes are not supported');
            }
            [$cols, $order] = xinfo_order($pdo->query('PRAGMA index_xinfo('.qi($name).')')->fetchAll(PDO::FETCH_ASSOC));
            foreach (dump_rows($pdo, $cols, 'FROM '.qi($s['tbl_name']).' ORDER BY '.implode(', ', $order)) as $r) {
                $line(['index' => $name, 'key' => $r]);
            }
            continue;
        }
        $pkIndex = null;
        foreach ($pdo->query('PRAGMA index_list('.qi($name).')')->fetchAll(PDO::FETCH_ASSOC) as $il) {
            if ($il['origin'] === 'pk') {
                $pkIndex = $il['name'];
            }
        }
        $info = $pdo->query('PRAGMA table_xinfo('.qi($name).')')->fetchAll(PDO::FETCH_ASSOC);
        $wr = $pdo->query('SELECT wr FROM pragma_table_list WHERE schema = \'main\' AND name = '.$pdo->quote($name))->fetchColumn();
        if ($wr) {
            $xinfo = array_filter($pdo->query('PRAGMA index_xinfo('.qi($pkIndex).')')->fetchAll(PDO::FETCH_ASSOC),
                fn ($x) => (int) $x['cid'] >= 0);
            [$cols, ] = xinfo_order($xinfo);
            [, $order] = xinfo_order(array_filter($xinfo, fn ($x) => $x['key']));
            foreach (dump_rows($pdo, $cols, 'FROM '.qi($name).' ORDER BY '.implode(', ', $order)) as $r) {
                $line(['table' => $name, 'values' => $r]);
            }
            continue;
        }
        // the rowid alias: a lone INTEGER primary key without a pk index
        $pks = array_values(array_filter($info, fn ($c) => (int) $c['pk'] > 0));
        $alias = count($pks) === 1 && strtoupper($pks[0]['type']) === 'INTEGER' && $pkIndex === null
            ? $pks[0]['name'] : null;
        $cols = ['rowid'];
        foreach ($info as $c) {
            if ((int) $c['hidden'] !== 0) {
                throw new RuntimeException('dump oracle: hidden/generated columns are not supported');
            }
            $cols[] = $c['name'] === $alias ? 'NULL' : qi($c['name']);
        }
        foreach (dump_rows($pdo, $cols, 'FROM '.qi($name).' ORDER BY rowid') as $r) {
            $line(['table' => $name, 'rowid' => array_shift($r), 'values' => $r]);
        }
    }
    return $out;
}

function run_dump(string $fixture): string
{
    $db = DB_ROOT."/fixtures/build/$fixture.sqlite";
    if (!is_file($db)) {
        fwrite(STDERR, "no fixture $db\n");
        exit(1);
    }
    return dump_db(fresh_copy($db));
}

function cases(string $mode): array
{
    if ($mode === 'dump') {
        $names = array_map(fn ($f) => basename($f, '.sql'), glob(DB_ROOT.'/fixtures/*.sql'));
        // (sqlmix: an expression index, which xinfo_order() cannot order)
        $names = array_values(array_filter($names, fn ($n) => !str_starts_with($n, 'bad_') && $n !== 'sqlmix'));
        sort($names);
        return $names;
    }
    $dir = $mode === 'sql' ? DB_ROOT.'/sql' : DB_ROOT.'/cases';
    $ext = $mode === 'sql' ? '.sql' : '.php';
    $names = array_map(fn ($f) => basename($f, $ext), glob("$dir/*$ext"));
    sort($names);
    return $names;
}

$mode = $argv[1] ?? null;
$case = $argv[2] ?? null;
if ($mode !== null && !in_array($mode, ['sql', 'tinker', 'dump'], true)) {
    fwrite(STDERR, "usage: run.php [sql|tinker|dump [case]]\n");
    exit(1);
}
build_fixtures();

if ($case !== null) {
    echo match ($mode) { 'sql' => run_sql($case), 'dump' => run_dump($case), default => run_tinker($case) };
    exit(0);
}
@mkdir(DB_ROOT.'/expected', 0777, true);
foreach ($mode ? [$mode] : ['sql', 'tinker', 'dump'] as $m) {
    foreach (cases($m) as $c) {
        $text = match ($m) { 'sql' => run_sql($c), 'dump' => run_dump($c), default => run_tinker($c) };
        file_put_contents(DB_ROOT."/expected/$m-$c.txt", $text);
        echo "  $m-$c\n";
    }
}
