"""Recalculate link loads and traffic from scenario inputs. Python 3.9+."""
from pathlib import Path
from fractions import Fraction
import json

ROOT = Path(__file__).resolve().parents[1]

def calculate():
    model = json.loads((ROOT / 'docs/workload.json').read_text(encoding='utf-8'))
    s = model['scenarios']
    r = {key: Fraction(v['daily'], 86400) for key, v in s.items()}
    p = {key: v['peak'] for key, v in s.items()}
    h = Fraction(str(model['cache_hit_ratio']))
    bg = model['background']
    expected = {}
    for ident, key in [('1a','S1'),('1b','S2'),('1c','S3'),('1d','S4'),
                       ('3a','S2'),('3b','S3'),('3c','S4')]:
        expected[ident] = (r[key], p[key])
    for ident in ['1e','3d','5c']:
        expected[ident] = (Fraction(str(bg['lifecycle_avg'])), bg['lifecycle_peak'])
    expected.update({
        '2': (r['S1'],p['S1']), '4a': (r['S1'],p['S1']),
        '4b': (r['S1']*(1-h),p['S1']*(1-h)),
        '5a': (r['S2']+r['S3'],p['S2']+p['S3']), '5b':(r['S4'],p['S4']),
        '6a': (r['S1'],p['S1']), '6b': (r['S1']*(1-h),p['S1']*(1-h)),
        '7a': (Fraction(str(bg['gc_rps'])),bg['gc_rps']),
        '7b': (Fraction(str(bg['cleanup_avg'])),bg['cleanup_peak']),
    })
    rows = {}
    for row in model['links']:
        a, peak = expected[row['id']]
        size = Fraction(str(row['request_kb'])) + Fraction(str(row['response_kb']))
        rows[row['id']] = dict(average_rps=float(a),peak_rps=float(peak),
            message_kb=float(size),average_mb_s=float(a*size/1000),peak_mb_s=float(peak*size/1000))
    groups = {key: {column:sum(rows[child][column] for child in children)
              for column in ['average_rps','peak_rps','average_mb_s','peak_mb_s']}
              for key, children in model['groups'].items()}
    return model, rows, groups

if __name__ == '__main__':
    model, rows, groups = calculate()
    print(json.dumps({'operations':rows,'links':groups},indent=2))
