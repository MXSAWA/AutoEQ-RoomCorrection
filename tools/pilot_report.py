"""Local-only pilot summary. Do not print IDs, names or free text."""
import argparse
import csv
from math import isfinite
from pathlib import Path
from statistics import median


def summarize(rows):
    groups = {"指导": [], "独立": []}
    seen = set()
    for index, row in enumerate(rows, 2):
        identity = row["匿名编号"].strip()
        group = row["指导方式"].strip()
        if not identity or identity in seen or group not in groups:
            raise ValueError(f"第 {index} 行编号缺失、重复或指导方式无效")
        seen.add(identity)
        for name, choices in (("独立完成", ("是", "否")), ("一致偏好", ("校正", "原声", "不确定", "")),
                              ("第七天状态", ("开启", "关闭", "未回复", ""))):
            if row[name].strip() not in choices:
                raise ValueError(f"第 {index} 行的{name}无效")
        for name in ("首次试听分钟", "可接受一次性价格元"):
            value = row[name].strip()
            if value and (not isfinite(float(value)) or float(value) < 0):
                raise ValueError(f"第 {index} 行的{name}无效")
        groups[group].append(row)
    result = ["AutoEQ 内测汇总 · 分母包含未完成和未回访", "价格为口头意愿，不代表成交。"]
    for label, cohort in groups.items():
        n = len(cohort)
        result.append(f"\n{label}组　{n} 人")
        if not n:
            continue
        for title, name, value in (("独立完成", "独立完成", "是"), ("偏好校正", "一致偏好", "校正"),
                                   ("偏好原声", "一致偏好", "原声"), ("第七天仍开启", "第七天状态", "开启")):
            count = sum(r[name].strip() == value for r in cohort)
            result.append(f"{title}　{count}/{n}（{count/n:.0%}）")
        missing = sum(r["第七天状态"].strip() in ("", "未回复") for r in cohort)
        result.append(f"未回访或无回复　{missing}")
        for name in ("首次试听分钟", "可接受一次性价格元"):
            values = [float(r[name]) for r in cohort if r[name].strip()]
            if values:
                result.append(f"{name} · 中位数 {median(values):g}（{len(values)} 人填答）")
    return "\n".join(result)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv_file", type=Path)
    args = parser.parse_args()
    with args.csv_file.open(encoding="utf-8-sig", newline="") as source:
        print(summarize(csv.DictReader(source)))
