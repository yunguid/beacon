"""Reads the report of macOS's `sample` and prints where the processor works, without the threads that wait. Temporary."""
import collections, re, subprocess, sys
WAIT = re.compile(r"mach_msg|workq_kernreturn|kevent|psynch|semwait|^__select|^poll|^__poll|__recv|^read$|^__read|__wait4|ulock_wait|sigsuspend|^__accept|semaphore_|kernel_trap_wait|swtch_pri|^__ppoll|nanosleep|thread_suspend|^_dispatch_semaphore|^__workq|^start_wqthread$|^thread_start$|^_pthread_start$|^kevent")
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
limit = float(sys.argv[2]) if len(sys.argv) > 2 else 1.5
try: text = subprocess.run(["xcrun", "swift-demangle", "--simplified"], input=text, text=True, capture_output=True, timeout=120).stdout or text
except Exception as e: print("no demangling:", e)
graph = text.split("Call graph:", 1)[-1].split("Total number in stack", 1)[0]
LINE = re.compile(r"^([ +!:|]*)(\d+) (.*?)(?:  \(in (.*?)\).*)?$")
root = {"n": 0, "name": "all", "lib": "", "kids": []}
stack = [(-1, root)]
for l in graph.splitlines():
    m = LINE.match(l)
    if not m: continue
    depth = len(m[1]); node = {"n": int(m[2]), "name": m[3].strip(), "lib": m[4] or "", "kids": []}
    while stack[-1][0] >= depth: stack.pop()
    stack[-1][1]["kids"].append(node); stack.append((depth, node))
self_, inclusive = collections.Counter(), collections.Counter()
def busy(node, above):
    key = f'{node["name"][:150]}  [{node["lib"]}]'
    own = node["n"] - sum(k["n"] for k in node["kids"]) if node is not root else 0
    if WAIT.search(node["name"]) or node["name"].startswith("Thread_"): own = 0
    first = key not in above
    total = max(0, own) + sum(busy(k, above | {key}) for k in node["kids"])
    if own > 0: self_[key] += own
    if first: inclusive[key] += total
    node["busy"] = total
    return total
sys.setrecursionlimit(20000)
total = busy(root, frozenset())
samples = max((k["n"] for k in root["kids"]), default=0)
print(f"BUSY {total} of {samples} samples = {100 * total / max(1, samples):.2f}% of one core")
print("--- at the top of the stack")
for k, n in self_.most_common(32): print(f"{100 * n / max(1, total):6.1f}%  {k}")
print("--- in the function and everything that it calls")
for k, n in inclusive.most_common(110): print(f"{100 * n / max(1, total):6.1f}%  {k}")
print("--- the tree")
def tree(node, depth):
    for k in sorted(node["kids"], key=lambda k: -k["busy"]):
        share = 100 * k["busy"] / max(1, total)
        if share < limit: continue
        print(f'{"  " * min(depth, 60)}{share:.1f}% {k["name"][:170]} [{k["lib"]}]'); tree(k, depth + 1)
tree(root, 0)
