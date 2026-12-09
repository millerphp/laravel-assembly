-- fixture: blog
-- Math functions (lang_mathfunc.html; this build has SQLITE_ENABLE_MATH_FUNCTIONS).
SELECT pi() AS a, typeof(pi()) AS b;
SELECT ceil(1.2) AS a, ceil(-1.2) AS b, ceiling(5) AS c, typeof(ceil(5)) AS d, ceil('2.5') AS e, ceil(NULL) AS f, ceil('x') AS g, floor(1.8) AS h, floor(-1.2) AS i, typeof(floor(-3)) AS j, floor(-0.5) AS k;
SELECT trunc(2.7) AS a, trunc(-2.7) AS b, trunc(5) AS c, typeof(trunc(5)) AS d, trunc(NULL) AS e, ceil(1e300) AS f, floor(x'41') AS g, ceil(9223372036854775807) AS h;
SELECT sqrt(16) AS a, sqrt(2) AS b, sqrt(-1) AS c, sqrt(0) AS d, sqrt(NULL) AS e, sqrt('9') AS f, sqrt(1e308) AS g, sqrt(0.5) AS h;
SELECT exp(0) AS a, exp(1) AS b, exp(-1) AS c, exp(10) AS d, exp(0.5) AS e, exp(709) AS f, exp(-745) AS g, exp(2.302585092994046) AS h;
SELECT ln(1) AS a, ln(2.718281828459045) AS b, ln(10) AS c, ln(0) AS d, ln(-1) AS e, ln(0.5) AS f, ln(1e-300) AS g, ln(123.456) AS h;
SELECT log(100) AS a, log10(1000) AS b, log(2, 8) AS c, log2(1024) AS d, log2(10) AS e, log10(2) AS f, log(10, 0) AS g, log(1, 10) AS h, log(0.5) AS i, log10(1e-5) AS j, log(3, 81) AS k, log(7) AS l;
SELECT pow(2, 10) AS a, power(2, 0.5) AS b, pow(-8, 1.0/3) AS c, pow(0, 0) AS d, pow(2, -1) AS e, pow(10, 20) AS f, pow(1.5, 2.5) AS g, pow(-2, 3) AS h, pow(0, -1) || '' AS i, pow(NULL, 2) AS j, pow(2.5, 3) AS k, pow(7, 0.1) AS l;
SELECT mod(7, 3) AS a, mod(-7, 3) AS b, mod(7.5, 2) AS c, mod(7, 0) AS d, mod(5, 2.5) AS e, typeof(mod(7, 3)) AS f, mod(NULL, 2) AS g, mod(-7.5, -2) AS h, mod(1e20, 3) AS i;
SELECT radians(180) AS a, degrees(3.141592653589793) AS b, radians(45) AS c, degrees(1) AS d, radians(-90) AS e;
SELECT sin(0) AS a, sin(1) AS b, cos(0) AS c, cos(1) AS d, tan(1) AS e, sin(3.141592653589793) AS f, cos(3.141592653589793) AS g, tan(0.5) AS h, sin(-0.5) AS i, cos(2) AS j, sin(100) AS k, tan(-2) AS l;
SELECT asin(1) AS a, acos(0) AS b, atan(1) AS c, asin(2) AS d, acos(-1) AS e, atan(-0.5) AS f, asin(0.5) AS g, acos(0.3) AS h, atan(100) AS i, atan2(1, 1) AS j, atan2(-1, -1) AS k, atan2(0, -1) AS l, atan2(1, 0) AS m;
SELECT sinh(1) AS a, cosh(1) AS b, tanh(1) AS c, asinh(1) AS d, acosh(2) AS e, atanh(0.5) AS f, acosh(0.5) AS g, atanh(1) || '' AS h, sinh(-0.25) AS i, cosh(0) AS j, tanh(20) AS k, asinh(-3) AS l;
SELECT sin(0.1) AS a, sin(0.7) AS b, sin(2.5) AS c, sin(10) AS d, sin(1e6) AS e, cos(0.1) AS f, cos(0.7) AS g, cos(2.5) AS h, cos(10) AS i, cos(1e6) AS j;
SELECT tan(0.1) AS a, tan(0.7) AS b, tan(1.5) AS c, tan(3) AS d, tan(1e6) AS e, exp(2) AS f, exp(3.3) AS g, exp(-0.1) AS h, exp(50) AS i, exp(-20.5) AS j;
SELECT ln(3) AS a, ln(1.1) AS b, ln(1e10) AS c, ln(7.77) AS d, log10(3) AS e, log10(7) AS f, log10(12345) AS g, log2(3) AS h, log2(0.3) AS i, log2(1e10) AS j;
SELECT pow(1.1, 10) AS a, pow(3, 0.5) AS b, pow(2, 0.3) AS c, pow(10, -3) AS d, pow(9.5, 1.7) AS e, pow(0.5, 100) AS f, pow(2, 1023.5) AS g, pow(-1, 0.5) AS h, power(4, 1.5) AS i, pow(1e-5, 0.25) AS j;
SELECT asin(0.1) AS a, asin(-0.9) AS b, acos(0.9) AS c, acos(-0.2) AS d, atan(0.2) AS e, atan(3) AS f, atan(-1e10) AS g, atan2(3, 4) AS h, atan2(-2, 5) AS i, atan2(0.5, -7) AS j;
SELECT sinh(2.5) AS a, cosh(-3) AS b, tanh(0.3) AS c, asinh(0.5) AS d, acosh(10) AS e, atanh(-0.3) AS f, sinh(0.001) AS g, tanh(-0.01) AS h, asinh(100) AS i, acosh(1) AS j;
SELECT sqrt(3) AS a, sqrt(10) AS b, sqrt(0.1) AS c, cbrt AS d FROM (SELECT 1 AS cbrt);
SELECT sin('x') AS a, cos(NULL) AS b, exp('1') AS c, ln('e') AS d, degrees(x'00') AS e, sqrt(-0.0) AS f;
SELECT ceil(-0.5) AS a, round(-0.5) AS b, trunc(-0.5) AS c, floor(0.5) AS d;
SELECT exp(1000) || '' AS a, typeof(exp(1000)) AS b;
SELECT pow(10, 400) || '' AS a, -pow(10, 400) || '' AS b, ln(pow(10, 400)) || '' AS c;
SELECT views, sqrt(views) AS s, ln(views) AS l, pow(views, 2) AS p, mod(views, 7) AS m FROM posts ORDER BY id;
