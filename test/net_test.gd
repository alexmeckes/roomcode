class_name NetTest
extends RefCounted
## Minimal assertion base for headless unit tests. No external dependencies.

var failures: Array[String] = []
var checks := 0
var completed := false

## Call as the last statement of every test. A test that aborts on a script error never reaches it.
func done() -> void:
	completed = true

func assert_true(cond: bool, msg: String = "") -> void:
	checks += 1
	if not cond:
		failures.append("assert_true failed: " + msg)

func assert_eq(a, b, msg: String = "") -> void:
	checks += 1
	if a != b:
		failures.append("assert_eq failed: %s != %s %s" % [str(a), str(b), msg])

func assert_almost(a: float, b: float, eps: float, msg: String = "") -> void:
	checks += 1
	if absf(a - b) > eps:
		failures.append("assert_almost failed: %f vs %f (eps %f) %s" % [a, b, eps, msg])

func assert_vec_almost(a: Vector3, b: Vector3, eps: float, msg: String = "") -> void:
	checks += 1
	if (a - b).length() > eps:
		failures.append("assert_vec_almost failed: %s vs %s (eps %f) %s" % [str(a), str(b), eps, msg])
