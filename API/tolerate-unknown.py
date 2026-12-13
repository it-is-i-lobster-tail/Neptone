#!/usr/bin/env python3 -I
"""Makes the generated client tolerate values a newer NeptoneD may send.

swift-openapi-generator emits closed enums, so one unknown enum value or `kind` would fail
the whole response. This rewrites, in place:

* every String raw-value enum into an open enum with `case _unknown(String)` that keeps
  `rawValue`, `init?(rawValue:)` (never nil) and `CaseIterable` (known cases only);
* every discriminated oneOf (`kind`) so an unknown discriminator decodes as
  `._unknown(kind)` instead of throwing.

Usage: tolerate-unknown.py FILE.swift...
"""
import re
import sys

ENUM = re.compile(
    r'^(?P<indent>[ \t]*)(?P<access>internal |public |)enum (?P<name>\w+): String, Codable, Hashable, Sendable, CaseIterable \{\n'
    r'(?P<body>(?:(?P=indent)    (?:case [^\n]+|///[^\n]*)\n)+)'
    r'(?P=indent)\}\n',
    re.M,
)
CASE = re.compile(r'case (`?\w+`?) = "((?:[^"\\]|\\.)*)"')


def open_enum(match):
    indent, access, name = match['indent'], match['access'], match['name']
    cases = CASE.findall(match['body'])
    if not cases:
        return match.group(0)
    i1 = indent + '    '
    i2 = i1 + '    '
    i3 = i2 + '    '
    lines = [f'{indent}{access}enum {name}: Codable, Hashable, Sendable, RawRepresentable, CaseIterable {{']
    for line in match['body'].splitlines():
        stripped = line.strip()
        if stripped.startswith('///'):
            lines.append(line)
        else:
            m = CASE.search(stripped)
            lines.append(f'{i1}case {m.group(1)}')
    lines.append(f'{i1}/// A value added by a newer server; kept verbatim.')
    lines.append(f'{i1}case _unknown(Swift.String)')
    lines.append(f'{i1}{access}static var allCases: [Self] {{ [{", ".join("." + c for c, _ in cases)}] }}')
    lines.append(f'{i1}{access}init?(rawValue: Swift.String) {{')
    lines.append(f'{i2}switch rawValue {{')
    for c, raw in cases:
        lines.append(f'{i2}case "{raw}": self = .{c}')
    lines.append(f'{i2}default: self = ._unknown(rawValue)')
    lines.append(f'{i2}}}')
    lines.append(f'{i1}}}')
    lines.append(f'{i1}{access}var rawValue: Swift.String {{')
    lines.append(f'{i2}switch self {{')
    for c, raw in cases:
        lines.append(f'{i2}case .{c}: "{raw}"')
    lines.append(f'{i2}case ._unknown(let value): value')
    lines.append(f'{i2}}}')
    lines.append(f'{i1}}}')
    lines.append(f'{i1}{access}init(from decoder: any Swift.Decoder) throws {{')
    lines.append(f'{i2}let value = try decoder.singleValueContainer().decode(Swift.String.self)')
    lines.append(f'{i2}self = Self(rawValue: value) ?? ._unknown(value)')
    lines.append(f'{i1}}}')
    lines.append(f'{i1}{access}func encode(to encoder: any Swift.Encoder) throws {{')
    lines.append(f'{i2}var container = encoder.singleValueContainer()')
    lines.append(f'{i2}try container.encode(rawValue)')
    lines.append(f'{i1}}}')
    lines.append(f'{indent}}}')
    del i3
    return '\n'.join(lines) + '\n'


THROW = re.compile(
    r'(?P<indent>[ \t]*)default:\n'
    r'(?P=indent)    throw Swift\.DecodingError\.unknownOneOfDiscriminator\(\n'
    r'(?:(?P=indent)        [^\n]*\n)+'
    r'(?P=indent)    \)\n'
)


def open_one_ofs(source):
    """Adds `_unknown(String)` to each enum whose decoder throws on an unknown discriminator."""
    out = source
    for m in list(THROW.finditer(source)):
        # The enclosing enum: the nearest preceding `enum X: Codable, Hashable, Sendable {`.
        head = list(re.finditer(r'^([ \t]*)(internal |public |)enum (\w+): Codable, Hashable, Sendable \{\n', source[:m.start()], re.M))[-1]
        indent, access, name = head.group(1), head.group(2), head.group(3)
        marker = f'{indent}{access}enum {name}: Codable, Hashable, Sendable {{\n'
        if f'/// tolerate-unknown: {name}' in out:
            continue
        out = out.replace(marker, marker + f'{indent}    /// tolerate-unknown: {name}\n{indent}    /// An item of a kind added by a newer server; skipped by the app.\n{indent}    case _unknown(Swift.String)\n', 1)
    out = THROW.sub(lambda m: f'{m["indent"]}default:\n{m["indent"]}    self = ._unknown(discriminator)\n', out)
    # Encoding an unknown item writes just its kind.
    out = re.sub(
        r'(?P<indent>[ \t]*)internal func encode\(to encoder: any Swift\.Encoder\) throws \{\n(?P=indent)    switch self \{\n(?P<cases>(?:(?P=indent)    case let \.\w+\(value\):\n(?P=indent)        try value\.encode\(to: encoder\)\n)+)(?P=indent)    \}\n',
        lambda m: m.group(0) if '_unknown' not in out[max(0, m.start() - 4000):m.start()] else
            f'{m["indent"]}internal func encode(to encoder: any Swift.Encoder) throws {{\n{m["indent"]}    switch self {{\n{m["cases"]}'
            f'{m["indent"]}    case let ._unknown(kind):\n{m["indent"]}        var container = encoder.container(keyedBy: CodingKeys.self)\n'
            f'{m["indent"]}        try container.encode(kind, forKey: .kind)\n{m["indent"]}    }}\n',
        out,
    )
    return out


for path in sys.argv[1:]:
    with open(path) as f:
        text = f.read()
    text = ENUM.sub(open_enum, text)
    text = open_one_ofs(text)
    with open(path, 'w') as f:
        f.write(text)
