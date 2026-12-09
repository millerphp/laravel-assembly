<?php
// Starter tinker case: arrays, list vs map encoding, helpers.
[1, 2, 3];
['a' => 1, 'b' => [true, false, null]];
[];
array_keys(['x' => 1, 'y' => 2]);
array_values(['x' => 1, 'y' => 2]);
array_merge([1, 2], [3], ['k' => 'v']);
array_reverse([1, 2, 3]);
array_slice([1, 2, 3, 4, 5], 1, 3);
range(1, 5);
implode(', ', ['a', 'b', 'c']);
explode(',', 'x,y,z');
count([1, [2, 3]]);
in_array(2, [1, 2, 3]);
[3 => 'a', 4 => 'b'];
[0 => 'a', 1 => 'b'];
