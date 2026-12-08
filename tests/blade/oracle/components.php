<?php

// PHP twins of the class components in app/View/components.s, so the oracle
// renders <x-greeting> the way real Blade would. Keep them in sync with
// app/View/Components/*.<arch>.s.

namespace App\View\Components;

use Illuminate\View\Component;

class Greeting extends Component
{
    public string $greeting;

    public function __construct(public string $name = 'world')
    {
        $this->greeting = 'Hello, '.$name.'!';
    }

    public function render()
    {
        return 'components.greeting';
    }
}
