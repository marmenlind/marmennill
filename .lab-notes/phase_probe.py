import sys,time,json,statistics
from pathlib import Path
sys.path.insert(0,'/harness')
from bench import LSPClient,read_proc_tree_rss_mb
class ProfileClient(LSPClient):
 def _dispatch_incoming(self,msg):
  if msg.get('method') in ('window/logMessage','$/progress'):
   print('event',round(time.monotonic()-t,2),json.dumps(msg.get('params')),flush=True)
  super()._dispatch_incoming(msg)
t=time.monotonic()
c=ProfileClient('/worktrees/crystalline/bin/crystalline',Path('/corpora-dev/lavinmq'))
t=time.monotonic(); print('init',c.initialize(60),flush=True)
p=Path('/corpora-dev/lavinmq/src/lavinmq/amqp/queue/queue.cr'); uri=c.ensure_open(p)
lat=[]
try:
 for i in range(40):
  r,ms,to,err=c.request('textDocument/hover',{'textDocument':{'uri':uri},'position':{'line':100,'character':8}},5)
  lat.append(ms)
  if i%5==0 or ms>200: print(round(time.monotonic()-t,2),'rss',round(read_proc_tree_rss_mb(c.proc.pid),2),'ms',round(ms,2),'answer',bool(r),'logs',c._stderr_tail[-3:],flush=True)
  time.sleep(1)
 print('median',statistics.median(lat),'slow',sum(x>200 for x in lat),'peak',c.peak_rss_mb,flush=True)
finally:
 c.proc.terminate()
