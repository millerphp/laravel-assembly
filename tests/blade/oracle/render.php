<?php
/*
 * The Blade oracle. Renders every tests/blade/views/cases/*.blade.html with
 * real Blade (illuminate/view) and writes tests/blade/expected/<case>.html.
 * The assembly engine must reproduce these byte for byte.
 *
 *   php tests/blade/oracle/render.php            all cases
 *   php tests/blade/oracle/render.php if-else    one case (also prints it)
 *
 * The environment here must match `laravel view:render` under tests/blade/run.sh:
 * same shared variables, same fixed CSRF token, same per-case session state
 * (tests/blade/state/<case>.tsv, see session.php).
 */

use Illuminate\Container\Container;
use Illuminate\Events\Dispatcher;
use Illuminate\Filesystem\Filesystem;
use Illuminate\Support\ViewErrorBag;
use Illuminate\View\Compilers\BladeCompiler;
use Illuminate\View\Engines\CompilerEngine;
use Illuminate\View\Engines\EngineResolver;
use Illuminate\View\Factory;
use Illuminate\View\FileViewFinder;

require __DIR__.'/vendor/autoload.php';
require __DIR__.'/components.php';
require __DIR__.'/session.php';         // csrf_token(), old(), session(), auth(), per-case state

const TEST_APP_NAME = 'Blade Test';
const TEST_CSRF_TOKEN = 'TESTTOKEN0000000000000000000000000000000';
const TEST_APP_ENV = 'testing';

/** The slice of Laravel's Application that compiled Blade calls (@env, @production). */
final class OracleApp
{
    public function environment(...$environments)
    {
        $environments = is_array($environments[0] ?? null) ? $environments[0] : $environments;
        return $environments === [] ? TEST_APP_ENV : in_array(TEST_APP_ENV, $environments, true);
    }

    /** Blade guesses class components as App\View\Components\<Name> (none exist here). */
    public function getLocale()
    {
        return 'en';
    }

    public function getNamespace()
    {
        return 'App\\';
    }
}

function __($key = null, $replace = [], $locale = null)
{
    return app('translator')->get($key, $replace, $locale);
}

function trans($key = null, $replace = [], $locale = null)
{
    return is_null($key) ? app('translator') : app('translator')->get($key, $replace, $locale);
}

function trans_choice($key, $number, array $replace = [], $locale = null)
{
    return app('translator')->choice($key, $number, $replace, $locale);
}

function app($abstract = null)
{
    static $app;
    $app ??= new OracleApp;
    return $abstract === null ? $app : Container::getInstance()->make($abstract);
}

$root = dirname(__DIR__);              // tests/blade
$views = $root.'/views';
$out = $root.'/expected';
$cache = sys_get_temp_dir().'/laravel-assembly-blade-oracle';
@mkdir($cache, 0777, true);
array_map('unlink', glob($cache.'/*.php') ?: []);

$container = new Container;
Container::setInstance($container);
$files = new Filesystem;

$compiler = new BladeCompiler($files, $cache);

$resolver = new EngineResolver;
$resolver->register('blade', fn () => new CompilerEngine($compiler, $files));

$finder = new FileViewFinder($files, [$views], ['blade.html', 'blade.php']);
$factory = new Factory($resolver, $finder, new Dispatcher($container));
$factory->addExtension('blade.html', 'blade');
$factory->setContainer($container);

$container->instance(\Illuminate\Contracts\View\Factory::class, $factory);
$container->instance('view', $factory);
$container->instance('blade.compiler', $compiler);
$container->instance(\Illuminate\Contracts\Foundation\Application::class, app());
// Translations: JSON files only (tests/blade/lang/<locale>.json), locale "en".
$translator = new \Illuminate\Translation\Translator(
    new \Illuminate\Translation\FileLoader($files, __DIR__.'/../lang'), 'en');
$container->instance('translator', $translator);
$compiler->anonymousComponentPath($views.'/components');
$compiler->component('dynamic-component', \Illuminate\View\DynamicComponent::class);
// Class components (x-dynamic-component) compile inline views into config('view.compiled').
$container->instance('config', new class($cache) {
    public function __construct(private string $compiled) {}
    public function get($key, $default = null) { return $key === 'view.compiled' ? $this->compiled : $default; }
});

// Laravel apps alias the common facades/helpers globally (config/app.php).
class_alias(\Illuminate\Support\Str::class, 'Str');
class_alias(\Illuminate\Support\Arr::class, 'Arr');

$factory->share('app_name', TEST_APP_NAME);
$factory->share('errors', new ViewErrorBag);

/**
 * A case's environment: a first line `{{-- env: NAME=value ... --}}`
 * (tests/blade/run.sh passes the same variables to `laravel view:render`).
 */
function case_env(string $path): array
{
    $env = [];
    if (preg_match('/^\{\{--\s*env:\s*(.*?)\s*--\}\}/', (string) file_get_contents($path), $m)) {
        foreach (preg_split('/\s+/', $m[1]) as $kv) {
            [$k, $v] = array_pad(explode('=', $kv, 2), 2, '');
            $env[$k] = $v;
        }
    }
    return $env;
}

/**
 * A case with MEMORY_REQUEST_LIMIT (or MEMORY_LIMIT) renders in a child PHP
 * with that memory_limit. A
 * fatal "Allowed memory size …" error leaves what was rendered (PHP flushes
 * the output buffers at shutdown) followed by the CLI's message, whose
 * " in <file> on line <n>" and stack trace are cut (our side has neither).
 */
function render_child(string $name, string $limit): string
{
    $cmd = escapeshellarg(PHP_BINARY).' -d memory_limit='.escapeshellarg($limit)
        .' -d display_errors=stdout -d log_errors=0 '
        .escapeshellarg(__FILE__).' --child '.escapeshellarg($name).' 2>/dev/null';
    $out = (string) shell_exec($cmd);
    return preg_replace('/ in \S+ on line \d+\n(Stack trace:\n(#\d+ .*\n)*)?/', "\n", $out);
}

/** Outputs above 1 MiB are kept as "md5 size" (<case>.md5) instead of the page. */
function write_golden(string $out, string $name, string $html): void
{
    @unlink("$out/$name.html");
    @unlink("$out/$name.md5");
    if (strlen($html) > 1048576) {
        file_put_contents("$out/$name.md5", md5($html).' '.strlen($html)."\n");
    } else {
        file_put_contents("$out/$name.html", $html);
    }
}

$child = ($argv[1] ?? null) === '--child';
$only = $child ? ($argv[2] ?? null) : ($argv[1] ?? null);
$cases = glob($views.'/cases/*.blade.html');
sort($cases);
$n = 0;
foreach ($cases as $path) {
    $name = basename($path, '.blade.html');
    if ($only !== null && $name !== $only) {
        continue;
    }
    $env = case_env($path);
    // MEMORY_REQUEST_LIMIT is PHP's per-request memory_limit (phase T);
    // MEMORY_LIMIT, the process total, stands in when only it is set
    $limit = $env['MEMORY_REQUEST_LIMIT'] ?? $env['MEMORY_LIMIT'] ?? null;
    if (!$child && $limit !== null) {
        $html = render_child($name, $limit);
    } else {
        $factory->share('errors', OracleState::load($root.'/state', $name));   // tests/blade/state/<case>.tsv
        $html = $factory->make('cases.'.$name)->render();
        $factory->flushState();
    }
    if ($child) {
        echo $html;
        exit(0);
    }
    write_golden($out, $name, $html);
    if ($only !== null) {
        echo strlen($html) > 1048576 ? md5($html).' '.strlen($html)."\n" : $html;
    }
    $n++;
}
fwrite(STDERR, "rendered $n case(s) with illuminate/view ".\Composer\InstalledVersions::getPrettyVersion('illuminate/view')."\n");
