"""Compare the one-converter trace outside its single qualified recovery."""
import re
import sys
from pathlib import Path

reference, candidate = (Path(path).read_text().splitlines() for path in sys.argv[1:])
begin, end = "H converter-recovery-begin", "H converter-recovery-end"
if candidate.count(begin) != 1 or candidate.count(end) != 1 or candidate.index(begin) >= candidate.index(end):
    sys.exit("FAIL: expected exactly one marked recovery")
offset = candidate.index(begin)
candidate = candidate[:offset] + candidate[candidate.index(end) + 1:]
if len(candidate) != len(reference):
    sys.exit(f"FAIL: {len(candidate)} lines outside recovery, expected {len(reference)}")

# Unit 1's later AUTH_WRITE challenges and AUTH_READ replies use the next
# challenge seed. Mask exactly data bits 1..8, preserving command and address,
# the valid bit, the register, the access direction and the repetition count.
payload = re.compile(r"^(?:W 0x000038 0x00020[ef]|R 0x00003c 0x09021[01])[0-9a-f]{2}(?: x[0-9]+)?$")
for i, (expected, actual) in enumerate(zip(reference, candidate)):
    if expected == actual:
        continue
    if i >= offset and payload.fullmatch(expected) and payload.fullmatch(actual):
        left, right = expected.split(), actual.split()
        if left[:2] == right[:2] and left[3:] == right[3:] and (int(left[2], 16) ^ int(right[2], 16)) & ~0x1fe == 0:
            continue
    sys.exit(f"FAIL: reference line {i + 1}\nexpected {expected}\n     got {actual}")
print("one-converter trace matches outside recovery")
