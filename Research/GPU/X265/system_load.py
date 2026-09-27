"""Read-only macOS background samples; ps CPU is rolling, not idle percentage."""
import os,re,subprocess,time,plistlib
from pathlib import Path

def sample(exclude=()):
 result={'time':time.time(),'load_average':list(os.getloadavg())}
 try:
  rows=subprocess.check_output(['ps','-axo','pid=,pcpu=,comm='],text=True).splitlines();background=[]
  for row in rows:
   parts=row.strip().split(None,2)
   if len(parts)!=3:continue
   pid=int(parts[0]);cpu=float(parts[1]);name=Path(parts[2]).name
   if pid in exclude or name in ['ps','vm_stat','pmset']:continue
   background.append({'name':name,'cpu_percent':cpu})
  result['background_top']=sorted(background,key=lambda p:p['cpu_percent'],reverse=True)[:10]
  result['editing_processes']=[p for p in background if any(x in p['name'].lower() for x in ['resolve','premiere','after effects','final cut','fusion'])]
  vm=subprocess.check_output(['vm_stat'],text=True);page=int(re.search(r'page size of (\d+)',vm).group(1))
  result['memory_mb']={k:round(int(v)*page/1024**2,1) for k,v in re.findall(r'^(Pages free|Pages active|Pages wired down|Pages occupied by compressor|Pages speculative):\s+(\d+)',vm,re.M)}
  devices=plistlib.loads(subprocess.check_output(['ioreg','-a','-r','-c','IOAccelerator','-d','1']))
  result['gpu_aggregate']=[{k:v for k,v in d.get('PerformanceStatistics',{}).items() if k in ['Device Utilization %','Renderer Utilization %','Tiler Utilization %','In use system memory']} for d in devices]
 except (ValueError,subprocess.SubprocessError,AttributeError,plistlib.InvalidFileException) as e:result['sampling_error']=str(e)
 return result

def thermal():
 try:return subprocess.check_output(['pmset','-g','therm'],text=True,stderr=subprocess.STDOUT).strip()
 except subprocess.SubprocessError as e:return str(e)
