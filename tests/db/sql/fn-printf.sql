-- fixture: blog
-- printf()/format(): SQLite's own printf (printf.c), not C's.
SELECT printf('%d|%i|%u', 42, -42, 7) AS a, printf('%5d|%-5d|%05d', 42, 42, 42) AS b, printf('%+d|% d|%+d', 5, 5, -5) AS c, printf('%,d', 1234567) AS d, printf('%,d', -1234) AS e, printf('%.3d', 7) AS f, printf('%8.3d|', 7) AS g;
SELECT printf('%d', '12abc') AS a, printf('%d', 3.99) AS b, printf('%d', -3.99) AS c, printf('%d', NULL) AS d, printf('%d') AS e, printf('%d', x'31') AS f, printf('%d', 9223372036854775807) AS g, printf('%d', -9223372036854775808) AS h, printf('%u', -1) AS i, printf('%d', 1e30) AS j;
SELECT printf('%x|%X|%o', 255, 255, 8) AS a, printf('%#x|%#X|%#o', 255, 255, 8) AS b, printf('%x', -1) AS c, printf('%08x', 3054) AS d, printf('%#o', 0) AS e, printf('%#x', 0) AS f, printf('%-6x|', 10) AS g;
SELECT printf('%f', 3.14159) AS a, printf('%.2f', 3.14159) AS b, printf('%10.3f|', 3.14159) AS c, printf('%-10.1f|', 2.25) AS d, printf('%010.2f', -3.5) AS e, printf('%+.1f', 2.0) AS f, printf('%.0f', 2.5) AS g, printf('%.0f', 3.5) AS h, printf('%#.0f', 3.0) AS i, printf('%f', 1e20) AS j;
SELECT printf('%e', 12345.678) AS a, printf('%E', 0.000123) AS b, printf('%.2e', 9.999) AS c, printf('%e', 0) AS d, printf('%.0e', 15) AS e, printf('%#.0e', 15) AS f, printf('%e', 1e-300) AS g, printf('%e', 1.5e300) AS h;
SELECT printf('%g', 100000) AS a, printf('%g', 1000000) AS b, printf('%g', 0.0001) AS c, printf('%g', 0.00001) AS d, printf('%G', 1e-10) AS e, printf('%.3g', 3.14159) AS f, printf('%#g', 1.5) AS g, printf('%g', 0) AS h, printf('%.0g', 123) AS i, printf('%g', 123456789) AS j;
SELECT printf('%!.15g', 0.1) AS a, printf('%!.20g', 0.1) AS b, printf('%.20g', 0.1) AS c, printf('%!g', 1.0) AS d, printf('%!.3f', 1.0) AS e, printf('%!e', 2.0) AS f, printf('%.30f', 0.1) AS g, printf('%!.30f', 0.1) AS h, printf('%.17g', 0.30000000000000004) AS i, printf('%!.17g', 0.30000000000000004) AS j;
SELECT printf('%f', 9e999) AS a, printf('%f', -9e999) AS b, printf('%+f', 9e999) AS c, printf('%05f', 9e999) AS d, printf('%e', 9e999) AS e, printf('%g', -9e999) AS f, printf('%10f|', 9e999) AS g;
SELECT printf('%,f', 1234567.891) AS a, printf('%,.2f', 1234.5) AS b, printf('%,d', 999) AS c, printf('%,d', 1000) AS d, printf('%,.0f', 1e9) AS e;
SELECT printf('%s', 'abc') AS a, printf('%5s|%-5s|', 'ab', 'ab') AS b, printf('%.2s', 'abcdef') AS c, printf('%s', NULL) AS d, printf('%s', 12) AS e, printf('%s', 1.5) AS f, printf('%s') AS g, printf('%.*s', 2, 'abcdef') AS h, printf('%*d', 6, 42) AS i, printf('%-*d|', 6, 42) AS j;
SELECT hex(printf('%.2s', 'héllo')) AS b, length(printf('%.2s', 'héllo')) AS c;
SELECT printf('%s', 'héllo') AS a, printf('%!.2s', 'héllo') AS c, printf('%6s|', 'é') AS d, printf('%!6s|', 'é') AS e, printf('%s', x'414243') AS f;
SELECT printf('%q', 'it''s') AS a, printf('%Q', 'it''s') AS b, printf('%Q', NULL) AS c, printf('%q', NULL) AS d, printf('%w', 'a"b') AS e, printf('%c', 'xyz') AS f, printf('%3c|', 'q') AS g, printf('%%') AS h, printf('100%%') AS i, printf('%q', 12) AS j;
SELECT printf('%z', 1) AS a, printf('abc%') AS b, printf('%5%') AS c, printf('%y', 2) AS d, printf('%n', 1) AS e;
SELECT printf('%lld|%lli|%llu', 1, 2, 3) AS a, printf('%ld', 5) AS b, printf('%hd', 70000) AS c;
SELECT printf('no args') AS a, printf(NULL) AS b, printf(123) AS c, printf('%d %s', 1) AS d, printf('%s %s', 'a', 'b', 'c') AS e, format('%d-%s', 7, 'x') AS f;
SELECT printf('%.3s|%.0s|', 'abcdef', 'xyz') AS a, printf('%10.4f|', 3.14159265) AS b, printf('% .3e', 1234.5) AS c, printf('%+.3g', 0.000012345) AS d, printf('%-+8.2f|', 3.14159) AS e;
SELECT printf('%.1f', 0.05) AS a, printf('%.1f', 0.15) AS b, printf('%.1f', 0.25) AS c, printf('%.2f', 1.005) AS d, printf('%.2f', 2.675) AS e, printf('%.3f', 1.0005) AS f, printf('%.0f', 0.5) AS g, printf('%.0f', 1.5) AS h, printf('%.15f', 0.1) AS i, printf('%.16f', 0.1) AS j;
SELECT printf('%d', 1.5e19) AS a, printf('%f', 123) AS b, printf('%f', '2.5') AS c, printf('%f', 'abc') AS d, printf('%f', NULL) AS e, printf('%e', x'31') AS f;
SELECT printf('%5.1s|', 'abc') AS a, printf('%-8q|', 'a''b') AS b, printf('%.3q', 'a''bcd') AS c, printf('%08.3f', 3.14159) AS d, printf('%-08d|', 5) AS e, printf('%x', 3.7) AS f, printf('%c', '') AS g, printf('%c', NULL) AS h;
SELECT printf('%.100f', 1.5) AS a;
SELECT printf('%g', 1e15) AS a, printf('%g', 123456) AS b, printf('%g', 1234567) AS c, printf('%.15g', 1e15) AS d, printf('%.16g', 1.1) AS e, printf('%.17g', 1.1) AS f, printf('%!.26g', 1.1) AS g, printf('%#.3g', 1) AS h, printf('%#x', -1) AS i;
SELECT printf('%d%%', 50) AS a, printf('%s=%d', 'x', 5) AS b, printf('%c%c', 'a', 'b') AS c, printf('[%*s]', -5, 'a') AS d, printf('[%.*f]', -1, 1.5) AS e, printf('[%*.*f]', 8, 2, 3.14159) AS f;
SELECT printf('%5.3d|%-5.3d|', -7, 7) AS a, printf('%+5d|', 0) AS b, printf('%#5o|', 8) AS c, printf('%.0d|', 0) AS d, printf('%,5d|', 1234) AS e, printf('%,010d', 1234567) AS f;
SELECT printf('%r', 1) AS a, printf('%p', 255) AS b, printf('%T', 1) AS c, printf('%r|%r|%r|%r|%r|%r', 2, 3, 4, 11, 12, 13) AS d, printf('%r|%r|%r', 21, 112, 0) AS e;
SELECT printf('abc%y', 1) AS a, printf('x%hd', 1) AS b, printf('%s%y', 'q') AS c, printf('%5.2y') AS d, printf('') AS e;
SELECT printf('%s|%d|%f', title, views, views / 7.0) AS p FROM posts ORDER BY id;
