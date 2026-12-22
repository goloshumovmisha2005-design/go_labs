#!/bin/bash
cd /home/user/go-course/au_guard || exit 1
B=./bin/au-guard
rm -f /tmp/f05; mkfifo /tmp/f05
(sleep 3 > /tmp/f05 &)
s=$(date +%s%3N); $B ingest --input - --timeout 100ms < /tmp/f05 >/dev/null 2>&1; rc=$?; e=$(date +%s%3N); echo "deadline_ms=$((e-s)) deadline_code=$rc"
$B ingest --input - --workers 1 --queue 1 < <(sleep 5) >/dev/null 2>&1 & p=$!; sleep 0.4; s=$(date +%s%3N); kill -INT $p; wait $p; rc=$?; e=$(date +%s%3N); echo "stdin_exit=$rc stdin_ms=$((e-s))"
python3 - <<'PY'
import os,fcntl,struct,subprocess,time,signal,threading
TIOCINQ=0x541B; F_SETPIPE_SZ=1031; F_GETPIPE_SZ=1032
r,w=os.pipe()
fcntl.fcntl(w,F_SETPIPE_SZ,4096)
cap=fcntl.fcntl(w,F_GETPIPE_SZ)
ir,iw=os.pipe()
p=subprocess.Popen(["./bin/au-guard","ingest","--input","-","--workers","1","--queue","1"],stdin=ir,stdout=w,stderr=subprocess.DEVNULL)
os.close(ir); os.close(w)
def feed():
    for i in range(1,2001):
        try: os.write(iw, ('{"id":"e%04d","kind":"auth","severity":1,"message":"x"}\n'%i).encode())
        except OSError: return
    os.close(iw)
threading.Thread(target=feed,daemon=True).start()
q=0; dl=time.time()+3
while time.time()<dl:
    q=struct.unpack('i',fcntl.ioctl(r,TIOCINQ,struct.pack('i',0)))[0]
    if q>0 and cap-q<64: break
    time.sleep(0.002)
t=time.time(); p.send_signal(signal.SIGINT); rc=p.wait(); ms=int((time.time()-t)*1000)
print("stdout_exit=%d stdout_ms=%d queued=%d capacity=%d"%(rc,ms,q,cap))
PY
echo MEASURE_DONE
