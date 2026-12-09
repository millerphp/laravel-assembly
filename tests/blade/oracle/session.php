<?php
/*
 * Session, CSRF, old input, $errors and auth for the oracle — stand-ins for
 * the illuminate/foundation helpers (csrf_token(), csrf_field(),
 * method_field(), old(), session(), auth()), which this dev-only install
 * does not have. They follow Laravel's implementations.
 *
 * Per-case state comes from tests/blade/state/<case>.tsv, which
 * `laravel view:render` reads too (tests/blade/run.sh passes it as
 * $BLADE_STATE). One entry per line, tab-separated:
 *
 *     error    <field>  <message>     a validation error ($errors, @error)
 *     old      <field>  <value>       flashed old input (old())
 *     session  <key>    <value>       session data (session(), @session)
 *     flash    <key>    <value>       flashed session data (same, for views)
 *     user     <id>                   the logged-in user (auth(), @auth)
 *
 * Blank lines, # comments and unknown kinds are ignored. Values are plain
 * strings (no escapes). Errors of one field must be on consecutive lines
 * (the assembly store keeps insertion order across fields).
 */

use Illuminate\Support\HtmlString;
use Illuminate\Support\MessageBag;
use Illuminate\Support\ViewErrorBag;

final class OracleState
{
    public static array $errors = [];
    public static array $old = [];
    public static array $session = [];
    public static ?int $user = null;

    /** Loads tests/blade/state/<case>.tsv (if any) and returns the case's $errors. */
    public static function load(string $stateDir, string $case): ViewErrorBag
    {
        self::$errors = self::$old = self::$session = [];
        self::$user = null;
        $file = "$stateDir/$case.tsv";
        if (is_file($file)) {
            foreach (file($file, FILE_IGNORE_NEW_LINES) as $line) {
                $f = explode("\t", $line, 3);
                if (count($f) < 2) {
                    continue;
                }
                [$kind, $key, $value] = [$f[0], $f[1], $f[2] ?? ''];
                match ($kind) {
                    'error' => self::$errors[$key][] = $value,
                    'old' => self::$old[$key] = $value,
                    'session', 'flash' => self::$session[$key] = $value,
                    'user' => self::$user = (int) $key,
                    default => null,
                };
            }
        }
        $bag = new ViewErrorBag;
        if (self::$errors) {
            $bag->put('default', new MessageBag(self::$errors));
        }
        return $bag;
    }
}

final class OracleSession
{
    public function get($key, $default = null)
    {
        return OracleState::$session[$key] ?? value($default);
    }

    public function has($key)
    {
        return isset(OracleState::$session[$key]);
    }

    public function token()
    {
        return TEST_CSRF_TOKEN;
    }
}

/** The users table (database/tables/users.s), without passwords. */
const ORACLE_USERS = [1 => ['id' => 1, 'name' => 'Demo User', 'email' => 'demo@example.com']];

final class OracleGuard
{
    public function guard($name = null)
    {
        return $this;
    }

    public function check()
    {
        return $this->user() !== null;
    }

    public function guest()
    {
        return ! $this->check();
    }

    public function id()
    {
        return $this->user()?->id;
    }

    public function user()
    {
        $id = OracleState::$user;
        return $id !== null && isset(ORACLE_USERS[$id]) ? (object) ORACLE_USERS[$id] : null;
    }
}

function csrf_token()
{
    return TEST_CSRF_TOKEN;
}

function csrf_field()
{
    return new HtmlString('<input type="hidden" name="_token" value="'.csrf_token().'" autocomplete="off">');
}

function method_field($method)
{
    return new HtmlString('<input type="hidden" name="_method" value="'.$method.'">');
}

function old($key = null, $default = null)
{
    return $key === null ? OracleState::$old : (OracleState::$old[$key] ?? value($default));
}

function session($key = null, $default = null)
{
    $session = new OracleSession;
    return $key === null ? $session : $session->get($key, $default);
}

function auth($guard = null)
{
    return new OracleGuard;
}
