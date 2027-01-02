#!/usr/bin/env python3
"""两版演员库 diff -> 增量 SQL 包（hongmeng-incremental v1）。

用法: make_incremental_sql.py old.db new.db out.sql.gz --base v8 --target v9

口径: 核心表新行 INSERT OR IGNORE; actresses 已有行头像/性别
补空 UPDATE; 番号/关联在合并库里已归一, 增量包原样带行,
App 单事务直合并现库秒级完成。整包只作首装/大版本。
"""
import argparse, gzip, sqlite3, sys

TABLES = [
    # (表, 主键列) 主键为空 = 全列比对去重
    ("videos", ["vod_id"]),
    ("actresses", ["cate_id"]),
    ("video_actress", ["vod_id", "cate_id"]),
    ("video_play_urls", ["vod_id", "url"]),
    ("video_category", ["vod_id"]),
    ("video_tag", ["vod_id", "tag_name"]),
    ("actress_detail", ["cate_id", "source_site"]),
    ("actress_class", ["cate_id", "class_name"]),
]

def esc(v):
    if v is None: return "NULL"
    if isinstance(v, (int, float)): return repr(v)
    return "'" + str(v).replace("'", "''") + "'"

def cols(db, table):
    return [r[1] for r in db.execute(f"PRAGMA table_info({table})")]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("old"); ap.add_argument("new"); ap.add_argument("out")
    ap.add_argument("--base", default=""); ap.add_argument("--target", default="")
    a = ap.parse_args()
    old = sqlite3.connect(f"file:{a.old}?mode=ro", uri=True)
    new = sqlite3.connect(f"file:{a.new}?mode=ro", uri=True)
    old_tables = {r[0] for r in old.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    new_tables = {r[0] for r in new.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    out = gzip.open(a.out, "wt", encoding="utf-8") if a.out.endswith(".gz") else open(a.out, "w", encoding="utf-8")
    out.write(f"-- hongmeng-incremental v1 base={a.base} target={a.target}\n")
    total = 0
    for table, pk in TABLES:
        if table not in new_tables:
            continue
        c = cols(new, table)
        if table not in old_tables:
            ddl = new.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone()[0]
            out.write(ddl.replace("CREATE TABLE", "CREATE TABLE IF NOT EXISTS", 1) + ";\n")
            rows = new.execute(f"SELECT {','.join(c)} FROM {table}")
        else:
            oc = cols(old, table)
            common = [x for x in c if x in oc]
            key = [x for x in pk if x in common] or common
            join = " AND ".join(f"o.{k}=n.{k}" for k in key)
            new.execute("ATTACH DATABASE ? AS old", (a.old,))
            rows = new.execute(
                f"SELECT {','.join('n.'+x for x in c)} FROM {table} n "
                f"LEFT JOIN old.{table} o ON {join} WHERE o.{key[0]} IS NULL")
        n = 0
        collist = ",".join(c)
        # 多行 VALUES(500行/句): 解析开销降两个数量级,
        # 22万行标签增量实测合并 11.5s 的大头就是逐句解析。
        buf = []
        for row in rows:
            buf.append("(" + ",".join(esc(v) for v in row) + ")")
            n += 1
            if len(buf) >= 500:
                out.write(f"INSERT OR IGNORE INTO {table}({collist}) VALUES{','.join(buf)};\n")
                buf = []
        if buf:
            out.write(f"INSERT OR IGNORE INTO {table}({collist}) VALUES{','.join(buf)};\n")
        print(f"{table}: +{n}")
        total += n
        try: new.execute("DETACH DATABASE old")
        except Exception: pass
    # actresses 补空: 头像/性别
    if "actresses" in old_tables and "actresses" in new_tables:
        new.execute("ATTACH DATABASE ? AS old", (a.old,))
        for col in ("avatar", "sex"):
            if col in cols(new, "actresses"):
                rows = new.execute(
                    f"SELECT n.cate_id, n.{col} FROM actresses n JOIN old.actresses o "
                    f"ON o.cate_id=n.cate_id WHERE (o.{col} IS NULL OR o.{col}='') "
                    f"AND n.{col} IS NOT NULL AND n.{col}<>''")
                n = 0
                for cate, val in rows:
                    out.write(f"UPDATE actresses SET {col}={esc(val)} WHERE cate_id={esc(cate)} "
                              f"AND ({col} IS NULL OR {col}='');\n")
                    n += 1
                print(f"actresses.{col} 补空: {n}"); total += n
        new.execute("DETACH DATABASE old")
    out.close()
    print(f"total statements: {total} -> {a.out}")

if __name__ == "__main__":
    main()
