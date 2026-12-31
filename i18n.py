#!/usr/bin/env python3
"""Repair Chinese (and other) translations after rebranding. Run from chromium/src.

A translation is looked up by a hash of the English text, so renaming the product
inside a message silently loses its translation.
"""
import glob
import hashlib
import os
import re
import xml.etree.ElementTree as ET

BRAND = 'Titanium'
OLD_BRANDS = ['Vanadium', 'Chromium', 'Chrome']

# zh-CN for strings that have no translation at all. Add your own here.
MANUAL = {
    'Close tabs on exit': '退出时关闭标签页',
    "Don't persist tabs between browsing sessions": '不在下次浏览时保留标签页',
    'Cross-origin referrer policy': '跨源 Referrer 政策',
    'Default': '默认',
    'Reduce cross-origin referrer': '精简跨源 Referrer',
    'Disable cross-origin referrer': '停用跨源 Referrer',
    'Open external links in incognito': '在无痕模式下打开外部链接',
    'Open links navigated by external apps in incognito tabs': '用无痕标签页打开其他应用发来的链接',
    'WebRTC IP handling policy': 'WebRTC IP 处理政策',
    'Default public and private interfaces': '默认的公共和专用接口',
    'Default public interface only': '仅默认的公共接口',
    'Disable non-proxied UDP': '禁用未经代理的 UDP',
    'Developer options': '开发者选项',
    'Password Manager': '密码管理工具',
    'Save passwords': '保存密码',
    'Auto Sign-in': '自动登录',
    'Saved passwords will appear here.': '保存的密码会显示在这里。',
}


def fingerprint(text):
    value = int(hashlib.md5(text.encode('utf-8')).hexdigest()[:16], 16)
    return value - (1 << 64) if value >> 63 else value


def message_id(text, meaning=''):
    value = fingerprint(text)
    if meaning:
        value = fingerprint(meaning) + (value << 1) + (1 if value < 0 else 0)
    return str(value & 0x7fffffffffffffff)


def content(node):
    """The English text as GRIT hashes it: placeholders become their names."""
    text = node.text or ''
    for child in node:
        if child.tag == 'ph':
            text += child.get('name').upper()
        text += child.tail or ''
    text = text.strip()
    if text.startswith("'''"):
        text = text[3:]
    if text.endswith("'''"):
        text = text[:-3]
    return text


def read(path):
    with open(path, encoding='utf-8', errors='surrogateescape') as f:
        return f.read()


def write(path, text):
    with open(path, 'w', encoding='utf-8', errors='surrogateescape') as f:
        f.write(text)


ENTRY = re.compile(r'<translation id="(\d+)"[^>]*>(.*?)</translation>', re.S)


def load_extra():
    """translations.tsv next to this script: English<TAB>Chinese, newlines written as \\n."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'translations.tsv')
    if not os.path.exists(path):
        return
    for line in read(path).splitlines():
        cells = line.split('\t')
        if len(cells) >= 2 and cells[1].strip():
            MANUAL[cells[0].replace('\\n', '\n')] = cells[1].replace('\\n', '\n')


def main():
    load_extra()
    files = [p for top in ('chrome', 'components', 'content', 'ui', 'extensions')
             for ext in ('grd', 'grdp')
             for p in glob.glob(f'{top}/**/*.{ext}', recursive=True)]
    trees = {}
    for path in files:
        try:
            trees[os.path.normpath(path)] = ET.fromstring(read(path))
        except ET.ParseError:
            pass

    # which zh-CN file serves each grd and the grdp parts it includes
    zh_of = {}

    def assign(path, xtb):
        if path in trees and path not in zh_of:
            zh_of[path] = xtb
            for part in trees[path].iter('part'):
                assign(os.path.normpath(os.path.join(os.path.dirname(path), part.get('file', ''))), xtb)

    for path, tree in trees.items():
        for f in tree.iter('file'):
            if f.get('lang') == 'zh-CN' and f.get('path', '').endswith('.xtb'):
                assign(path, os.path.normpath(os.path.join(os.path.dirname(path), f.get('path'))))

    xtbs = {os.path.normpath(p): dict(ENTRY.findall(read(p)))
            for top in ('chrome', 'components', 'content', 'ui', 'extensions')
            for p in glob.glob(f'{top}/**/*.xtb', recursive=True)}
    new = {p: {} for p in xtbs}
    remapped, added, untranslatable_fixed, seen_manual = set(), 0, set(), set()

    for path, tree in trees.items():
        for node in tree.iter('message'):
            text = content(node)
            meaning = node.get('meaning', '')
            wanted = message_id(text, meaning)
            if BRAND in text:
                candidates = [message_id(text.replace(BRAND, b), meaning) for b in OLD_BRANDS]
                for xtb, entries in xtbs.items():
                    if wanted in entries:
                        continue
                    for old in candidates:
                        if old in entries:
                            body = entries[old]
                            for b in OLD_BRANDS:
                                if b not in text:  # keep e.g. "Chrome Web Store"
                                    body = body.replace(b, BRAND)
                            new[xtb][wanted] = body
                            remapped.add(wanted)
                            break
            zh = zh_of.get(path)
            if text in MANUAL and zh in xtbs:
                seen_manual.add(text)
                if node.get('translateable') == 'false':
                    untranslatable_fixed.add((path, node.get('name')))
                if wanted not in xtbs[zh] and wanted not in new[zh]:
                    body = MANUAL[text].replace('&', '&amp;').replace('<', '&lt;')
                    # placeholder names in the Chinese text become placeholder tags again
                    names = sorted({p.get('name') for p in node.findall('ph')}, key=len, reverse=True)
                    if names:
                        body = re.sub('|'.join(re.escape(n.upper()) for n in names),
                                      lambda m: '<ph name="%s" />' % m.group(0), body)
                    new[zh][wanted] = body
                    added += 1

    # everything that will still show up in English
    missing = {}
    for path, tree in trees.items():
        zh = zh_of.get(path)
        if zh not in xtbs:
            continue
        for node in tree.iter('message'):
            text = content(node)
            wanted = message_id(text, node.get('meaning', ''))
            hidden = node.get('translateable') == 'false' and text not in MANUAL
            if text and not hidden and wanted not in xtbs[zh] and wanted not in new[zh]:
                key = text.replace('\n', '\\n').replace('\t', ' ')
                missing.setdefault(key, f"{path}:{node.get('name')}")
    write('untranslated-zh-CN.tsv', ''.join(f'{k}\t\t{v}\n' for k, v in missing.items()))
    print(f'i18n: {len(missing)} messages still have no zh-CN text, see untranslated-zh-CN.tsv')

    for path, name in untranslatable_fixed:
        text = read(path)
        text = re.sub(r'<message\b[^>]*\bname="%s"[^>]*>' % re.escape(name),
                      lambda m: m.group(0).replace(' translateable="false"', ''), text)
        write(path, text)

    for xtb, entries in new.items():
        if entries:
            lines = ''.join(f'<translation id="{i}">{body}</translation>\n' for i, body in entries.items())
            write(xtb, read(xtb).replace('</translationbundle>', lines + '</translationbundle>'))

    print(f'i18n: restored {len(remapped)} rebranded messages, added {added} manual translations')
    print('i18n: not found in any .grd:', sorted(set(MANUAL) - seen_manual))


if __name__ == '__main__':
    main()
