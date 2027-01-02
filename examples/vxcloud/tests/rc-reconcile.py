"""Match the last task request to committed call/audit records in the test database."""
from collections import Counter
from pathlib import Path
import json
# Keep connection initialization shared with the sampler.
import sys
import importlib.util
spec=importlib.util.spec_from_file_location('observe',Path(__file__).with_name('rc-observe.py'))
observer=importlib.util.module_from_spec(spec)
spec.loader.exec_module(observer)
def reconcile():
    calls={(env,request):status for env,request,status in observer.rows('SELECT env_id,request_id,status FROM wcp_function_logs') if request.startswith('task_')}
    audit={(env,request):outcome for env,request,outcome in observer.rows("SELECT env_id,request_id,outcome FROM wcp_operation_audit WHERE action='task.run'")}
    jobs=observer.rows('SELECT env_id,last_request,task_state,last_error FROM wcp_tasks')
    states=Counter((env,state,error or '-',calls.get((env,req),'-'),audit.get((env,req),'-')) for env,req,state,error in jobs)
    return {'attempts':[' '.join(k)+' '+str(n) for k,n in sorted(states.items())],'logged':len(calls),'audit':len(audit)}
result=reconcile()
(observer.out/'reconcile.json').write_text(json.dumps(result))
print(json.dumps(result))
