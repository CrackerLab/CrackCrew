---
name: office-docs
description: 读取与生成办公文档（PDF、Word .docx、Excel .xlsx、PPT .pptx）。当用户要求阅读 PDF/Word/Excel 附件，或要求交付可打印、可转发的合同、报告、表格、演示稿文件时必须使用本技能。
---

# 办公文档读写与排版技能（PDF / Word / Excel / PPT）

本机已预装隔离 Python 文档环境：`~/CrackCrew/.venv/bin/python`（含 `pypdf`、`pdfplumber`、`python-docx`、`openpyxl`、`python-pptx`、`reportlab`）。
所有生成的最终交付文件直接写入**当前任务目录**，完成后在群聊中用 2-3 句话汇报关键内容与文件名。

## 1. 读取现有文档

- **读取 PDF 文本与表格**（优先用 `pdfplumber` 保留表格结构，纯文本可用 `pypdf`）：
  ```bash
  ~/CrackCrew/.venv/bin/python -c "
  import pdfplumber, sys
  with pdfplumber.open(sys.argv[1]) as pdf:
      for i, p in enumerate(pdf.pages, 1):
          print(f'--- Page {i} ---')
          print(p.extract_text() or '')
          for t in p.extract_tables():
              for row in t: print('\t'.join(c or '' for c in row))
  " <文件路径.pdf>
  ```
- **读取 Word (`.docx`)**（遍历段落与表格，确保不遗漏合同表格条款）：
  ```bash
  ~/CrackCrew/.venv/bin/python -c "
  import docx, sys
  d = docx.Document(sys.argv[1])
  for p in d.paragraphs:
      if p.text.strip(): print(p.text)
  for idx, t in enumerate(d.tables, 1):
      print(f'--- Table {idx} ---')
      for row in t.rows: print('\t'.join(c.text.strip().replace('\n',' ') for c in row.cells))
  " <文件路径.docx>
  ```
- **读取 Excel (`.xlsx`)**：用 `openpyxl.load_workbook(path, data_only=True)` 逐 sheet 打印表头与关键行。
- **读取 PPT (`.pptx`)**：用 `pptx.Presentation(path)` 逐页提取标题、正文和表格。

## 2. 生成规范中文交付文档

### Word (`.docx`) — 合同 / 方案 / 正式文档
- 使用 `python-docx`：
  - 页面统一 A4，上下边距 2.54cm、左右 2.8cm；
  - 全局正文字体设为 `PingFang SC` 或 `宋体`（同时设置 `rFonts` 的 `w:eastAsia` 属性，确保 macOS Word / WPS / Pages 均不乱码）；
  - 合同类文档：居中加粗主标题（16-18pt）、甲乙双方信息表或下划线填空占位符（如 `________`）、条款分明（一、二、三）、末尾留规范双栏签字盖章区（甲方/乙方、授权代表、日期）；
  - 金额、日期、试用期、法规依据等待确认项一律用清晰括号或下划线标明，不擅自杜撰未确认数字。

### Excel (`.xlsx`) — 对比表 / 财务预算 / 报价与排期
- 使用 `openpyxl`：
  - 首行冻结（`ws.freeze_panes = 'A2'`），表头加浅灰底色与加粗；
  - 汇总行优先写 Excel 公式（`SUM` / `AVERAGE`）而非写死结果；
  - 自动按中文宽字符（按 2 倍宽度估算）调整列宽并开启 `wrap_text=True`，数值列统一千分位或两位小数格式。

### PDF (`.pdf`) — 定稿发送版
- 使用 `reportlab` 注册 macOS 系统内置中文字体（按顺序检测 `/System/Library/Fonts/STHeiti Medium.ttc`、`/System/Library/Fonts/Supplemental/Songti.ttc`、`PingFang.ttc`），避免中文方块乱码。

### PPT (`.pptx`) — 汇报与宣讲稿
- 使用 `python-pptx`（16:9 宽屏），每页一个核心结论标题 + 3-5 条精炼要点，留白充足，不堆大段文字。

## 3. 交付前自检
- 生成后务必用脚本回读一遍文件（检查文件大小 > 0、无报错、核心段落/表格完整），再在群聊汇报。
