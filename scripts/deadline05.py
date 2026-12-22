import subprocess, time, os
r, w = os.pipe()
t = time.time()
p = subprocess.Popen(["./bin/au-guard", "ingest", "--input", "-", "--timeout", "100ms"],
                     stdin=r, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
os.close(r)
rc = p.wait()
print("DL_MS=%d DL_CODE=%d" % (int((time.time() - t) * 1000), rc))
