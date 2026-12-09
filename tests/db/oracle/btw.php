<?php
/*
 * The oracle for the btw: cases (the storage write layer, D4). Each
 * tests/db/btw/<case>.btw script (the `laravel __btw` language, documented
 * in framework/Database/Sqlite/WriteTest.arm64.s) is translated to SQL and
 * run through PDO sqlite on a new database file; the golden is what `count`
 * printed, then "--- state" and tests/db/btw/state.sh of the final file
 * (the real sqlite3 CLI's view). Our side runs the script with `laravel __btw`
 * and appends the same state.sh output (tests/db/run.sh).
 *
 *   php tests/db/oracle/btw.php            every case → tests/db/expected/btw-<case>.txt
 *   php tests/db/oracle/btw.php basic      one case: print it (writes nothing)
 */
error_reporting(E_ALL);
const DB_ROOT = __DIR__.'/..';

function blob_b(int $rowid, int $n): string
{
    $base = ($rowid & 0xff) * 7;
    $s = '';
    for ($k = 0; $k < $n; $k++) {
        $s .= chr(($base + $k * 13) & 0xff);
    }
    return $s;
}

/** A value token → [PDO type, value] (floats as an exact SQL literal). */
function value(string $tok): array
{
    if ($tok === 'n') {
        return [PDO::PARAM_NULL, null];
    }
    $kind = $tok[0];
    $rest = substr($tok, 2);
    switch ($kind) {
        case 'i': return [PDO::PARAM_INT, (int) $rest];
        case 'f': return ['float', unpack('E', hex2bin($rest))[1]];
        case 's': return [PDO::PARAM_STR, $rest];
        case 'x': return [PDO::PARAM_LOB, hex2bin($rest)];
    }
    [$count, $c] = explode(':', $rest, 2);
    if ($kind === 'S') {
        return [PDO::PARAM_STR, str_repeat($c[0], (int) $count)];
    }
    $hh = hexdec($c);
    $s = '';
    for ($k = 0; $k < (int) $count; $k++) {
        $s .= chr(($hh + $k) & 0xff);
    }
    return [PDO::PARAM_LOB, $s];
}

function float_sql(float $f): string
{
    $s = sprintf('%.17e', $f);
    return $s;
}

function run_case(string $case): string
{
    $file = DB_ROOT."/btw/$case.btw";
    $db = tempnam(sys_get_temp_dir(), 'btworacle');
    unlink($db);
    register_shutdown_function(function () use ($db) {
        @unlink($db);
        @unlink("$db-journal");
    });
    $pdo = new PDO("sqlite:$db");
    $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
    $out = '';
    $depth = 0;
    foreach (file($file, FILE_IGNORE_NEW_LINES) as $line) {
        $line = trim(preg_replace('/#.*/', '', $line));
        if ($line === '') {
            continue;
        }
        $a = preg_split('/[ \t]+/', $line);
        switch ($a[0]) {
            case 'pagesize': $pdo->exec("PRAGMA page_size = $a[1]"); break;
            case 'begin': $pdo->exec('BEGIN'); $depth = 0; break;
            case 'commit': $pdo->exec('COMMIT'); break;
            case 'rollback': $pdo->exec('ROLLBACK'); break;
            case 'spopen': $pdo->exec('SAVEPOINT s'.$depth++); break;
            case 'sprelease': $pdo->exec("RELEASE s$a[1]"); $depth = (int) $a[1]; break;
            case 'sprollback': $pdo->exec("ROLLBACK TO s$a[1]"); $depth = (int) $a[1] + 1; break;
            case 'table': $pdo->exec("CREATE TABLE $a[1](a, b)"); break;
            case 'index':
                $cols = match ($a[3] ?? '') { 'desc' => 'a DESC', 'nocase' => 'a COLLATE NOCASE', default => 'a' };
                $pdo->exec("CREATE INDEX $a[1] ON $a[2]($cols)");
                break;
            case 'drop': $pdo->exec("DROP TABLE $a[1]"); break;
            case 'clear': $pdo->exec("DELETE FROM $a[1]"); break;
            case 'ins':
                [$type, $v] = value($a[3]);
                $sql = "INSERT OR REPLACE INTO $a[1](rowid, a, b) VALUES (?, "
                    .($type === 'float' ? float_sql($v) : '?').', ?)';
                $st = $pdo->prepare($sql);
                $st->bindValue(1, (int) $a[2], PDO::PARAM_INT);
                $i = 2;
                if ($type !== 'float') {
                    $st->bindValue($i++, $v, $type);
                }
                $st->bindValue($i, blob_b((int) $a[2], (int) $a[4]), PDO::PARAM_LOB);
                $st->execute();
                break;
            case 'del':
                $pdo->prepare("DELETE FROM $a[1] WHERE rowid = ?")->execute([(int) $a[2]]);
                break;
            case 'delrange':
                $st = $pdo->prepare("DELETE FROM $a[1] WHERE rowid BETWEEN ? AND ?");
                $st->bindValue(1, (int) $a[2], PDO::PARAM_INT);
                $st->bindValue(2, (int) $a[3], PDO::PARAM_INT);
                $st->execute();
                break;
            case 'uv': $pdo->exec("PRAGMA user_version = $a[1]"); break;
            case 'appid': $pdo->exec("PRAGMA application_id = $a[1]"); break;
            case 'count': $out .= $pdo->query("SELECT count(*) FROM $a[1]")->fetchColumn()."\n"; break;
            default:
                fwrite(STDERR, "$file: no oracle for '$a[0]'\n");
                exit(1);
        }
    }
    $pdo = null;
    return $out."--- state\n".shell_exec('sh '.escapeshellarg(DB_ROOT.'/btw/state.sh').' '.escapeshellarg($db));
}

if (isset($argv[1])) {
    echo run_case($argv[1]);
    exit(0);
}
@mkdir(DB_ROOT.'/expected', 0777, true);
foreach (glob(DB_ROOT.'/btw/*.btw') as $f) {
    $c = basename($f, '.btw');
    file_put_contents(DB_ROOT."/expected/btw-$c.txt", run_case($c));
    echo "  btw-$c\n";
}
