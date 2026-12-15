"""Bounded PC-side operation timing; contains no RF samples."""
from collections import deque
import json,time
from pathlib import Path
class SendTrace:
    def __init__(self,path,capacity=8192):
        self.path=Path(path);self.rows=deque(maxlen=capacity)
    def call(self,operation,sequence,function,*args):
        row=dict(operation=operation,sequence=sequence,start=time.perf_counter(),ok=False)
        try:
            result=function(*args);row['ok']=True;return result
        finally:
            row['end']=time.perf_counter();self.rows.append(row)
    def close(self):
        self.path.write_text(json.dumps(dict(clock='PC perf_counter; compare durations and block IDs, not HPS absolute times',events=list(self.rows)))+'\n')
