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

$only = $argv[1] ?? null;
$cases = glob($views.'/cases/*.blade.html');
sort($cases);
$n = 0;
foreach ($cases as $path) {
    $name = basename($path, '.blade.html');
    if ($only !== null && $name !== $only) {
        continue;
    }
    $factory->share('errors', OracleState::load($root.'/state', $name));   // tests/blade/state/<case>.tsv
    $html = $factory->make('cases.'.$name)->render();
    $factory->flushState();
    file_put_contents("$out/$name.html", $html);
    if ($only !== null) {
        echo $html;
    }
    $n++;
}
fwrite(STDERR, "rendered $n case(s) with illuminate/view ".\Composer\InstalledVersions::getPrettyVersion('illuminate/view')."\n");
