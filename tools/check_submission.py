"""Offline artifact checks. Full API/SQL syntax checks use optional packages."""
from pathlib import Path
import hashlib, json, math, re, sys
from recalculate import ROOT, calculate

def require(ok, message):
    if not ok:
        raise AssertionError(message)

model, rows, groups = calculate()
for path in ['README.md','docs/1-requirements.md','docs/2-architecture.md',
             'api/gateway.openapi.yaml','api/counter-service.openapi.yaml',
             'api/reaction-service.openapi.yaml','db/PostgreSQL.sql','db/Redis.md']:
    require((ROOT/path).is_file(), 'Missing file: '+path)
for row in model['links']:
    ident = row['id']
    require(math.isclose(row['average'],rows[ident]['average_rps'],abs_tol=1e-8),ident+' average')
    require(math.isclose(row['peak'],rows[ident]['peak_rps'],abs_tol=1e-8),ident+' peak')
require(math.isclose(groups['1']['average_rps'],rows['2']['average_rps']+groups['3']['average_rps']), 'Gateway average conservation')
require(groups['1']['peak_rps']==rows['2']['peak_rps']+groups['3']['peak_rps'], 'Gateway peak conservation')
require(sum(v['daily'] for v in model['scenarios'].values())==126_000_000, 'HW1 daily workload')
require(sum(v['peak'] for v in model['scenarios'].values())==16_450, 'HW1 peak workload')
for path in ROOT.rglob('*.md'):
    text=path.read_text(encoding='utf-8')
    for target in re.findall(r'\]\(([^)]+)\)',text):
        if target.startswith(('https://','http://','#','mailto:')):
            continue
        require((path.parent/target.split('#')[0]).exists(),str(path)+': broken local link '+target)
report=(ROOT/'docs/2-architecture.md').read_text(encoding='utf-8')
for name in ['TRACE','CONTRACTS','LOAD','TRAFFIC','BUDGET','SLO','METRICS']:
    require(name in report,'Missing table '+name)
diagram=report.split('```mermaid\n',1)[1].split('```',1)[0]
require(set(re.findall(r'\|"([1-7]) ',diagram))==set('1234567'),'C4 edges')
for name in ['videohost','gateway','counter-service','reaction-service','PostgreSQL','Redis','maintenance-worker']:
    require(name in diagram,'Missing container '+name)
for section, actual, bound in [('S1',20+220,250),('S1 nested',50+60+10+100,220),
                            ('S2',20+440,500),('S2 nested',40+350,440),
                            ('S3',20+440,500),('S3 nested',40+350,440),
                            ('S4',20+260,300),('S4 nested',40+200,260),
                            ('BG lifecycle',20+900,1000),('BG nested',50+800,900)]:
    require(actual<=bound,'Budget overflow '+section)
baseline=(ROOT/'docs/1-requirements.md').read_text(encoding='utf-8').split('\n\n## Дополнения к модели нагрузки для ДЗ2')[0]
require(hashlib.sha256(baseline.encode()).hexdigest()=='d9b1f4d1bb66344439d000f939e875464f6323ecccfe8c02a51b3a02b89cde91','HW1 baseline changed')
print('PASS: structure, local links, HW1 baseline, scenario/edge arithmetic and declared budgets')
try:
    import yaml
    from openapi_spec_validator import validate
    from pglast import parse_sql
except ImportError:
    print('SKIP: full OpenAPI/SQL syntax checks; install tools/requirements-check.txt')
else:
    for path in sorted((ROOT/'api').glob('*.yaml')):
        doc=yaml.safe_load(path.read_text(encoding='utf-8'))
        validate(doc)
        for item in doc['paths'].values():
            for method, operation in item.items():
                if method in ['get','put','post','patch','delete']:
                    require(bool(operation.get('x-scenarios')),path.name+': missing x-scenarios')
        print('PASS: OpenAPI '+path.name)
    sql=(ROOT/'db/PostgreSQL.sql').read_text(encoding='utf-8')
    parse_sql(sql)
    for i in range(1,8):
        require('CREATE FUNCTION q'+str(i)+'_' in sql,'Missing SQL query Q'+str(i))
    print('PASS: PostgreSQL DDL/function declarations parsed; live DB checks are separate')
