<?php
// Starter tinker case: json_decode/json_encode round trips.
json_decode('{"a":1,"b":[1,2,{"c":null}]}', true);
json_encode(['url' => 'https://laravel.com/docs', 'n' => 5]);
json_decode('[1,"two",true]');
json_decode('"été"');
['nested' => ['deep' => ['deeper' => 'value']]];
