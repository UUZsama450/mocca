#!/usr/bin/env python3
"""Compile the production chat transport for fixture checks or opt-in live checks.

Only localization, app preferences and tool result value types are supplied by
the host. Requests, streaming decoders and tool round trips use AIChatService.
No app data or provider credentials are included in reports.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def block(source, marker):
    start = source.index(marker)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--source', type=Path)
    parser.add_argument('--harness', type=Path)
    parser.add_argument('--argument', action='append', default=[])
    parser.add_argument('--live-key-file', type=Path)
    parser.add_argument('--live-base', default='https://openrouter.ai/api/v1')
    parser.add_argument('--live-model')
    parser.add_argument('--live-tools', action='store_true')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    source_path = args.source or ROOT / 'Mocca/AIChatService.swift'
    source = source_path.read_text()
    (args.output / 'Service.swift').write_text(source.split('@MainActor\nfinal class OCRService')[0])
    tools = (ROOT / 'Mocca/ToolCalling.swift').read_text()
    support = 'import Foundation\n'
    for name in ['ToolCallInfo', 'ToolResultInfo']:
        support += block(tools, 'struct ' + name + ':') + '\n'
    generation = (ROOT / 'Mocca/GenerationFeatures.swift').read_text()
    support += block(generation, 'enum ExternalImageGenerationAPIStyle:') + '\n'
    support += block(generation, 'extension ProviderConfiguration {') + '\n'
    if 'let mistralEntries:' not in source:
        support += 'extension ChatRequestMessage { var mistralEntries: [[String: Any]]? { nil } }\n'
    support += '''
typealias ToolCallHandler = @Sendable (String, [String: Any], String?) async -> String
enum AppPreferences { static func loadProxySettings() -> ProxySettings { ProxySettings() } }
enum ErrorLocalization {
    static func lookup(_ text: String) -> String { text }
    static func format(_ text: String, _ args: [String]) -> String { String(format: text, arguments: args) }
}
typealias L10n = ErrorLocalization
enum ExternalImageGenerationService {
    struct Output { let data: Data; let mimeType: String }
    static func generate(provider: ProviderConfiguration, modelID: String, prompt: String, references: [ImageGenerationReference]) async throws -> [Output] {
        throw AIChatServiceError.invalidGeneratedImage
    }
}
'''
    (args.output / 'Support.swift').write_text(support)
    files = [ROOT / 'Mocca/ProviderModels.swift', ROOT / 'Mocca/OpenAIRequestPolicy.swift', ROOT / 'Mocca/MistralProtocol.swift', ROOT / 'Mocca/NativeWebSearch.swift', ROOT / 'Mocca/ImageGenerationProtocol.swift', ROOT / 'Mocca/MarkdownLiteralRanges.swift', args.output / 'Service.swift',
             args.output / 'Support.swift', args.harness or Path(__file__).with_suffix('.swift')]
    build = subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', '-parse-as-library',
                            *map(str, files), '-o', str(args.output / 'runner')],
                           text=True, capture_output=True)
    (args.output / 'build.log').write_text(build.stdout + build.stderr)
    if build.returncode:
        print(build.stdout + build.stderr)
        raise SystemExit(build.returncode)
    command = [str(args.output / 'runner'), str(args.output / 'results.json')] + args.argument
    if args.live_key_file:
        command += [str(args.live_key_file), args.live_base]
        if args.live_model:
            command += [args.live_model, 'tools' if args.live_tools else 'chat']
    run = subprocess.run(command, text=True, capture_output=True, timeout=240)
    (args.output / 'run.log').write_text(run.stdout + run.stderr)
    print(run.stdout + run.stderr)
    report = json.loads((args.output / 'results.json').read_text())
    report['source_sha256'] = hashlib.sha256(source.encode()).hexdigest()
    report['source_path'] = str(source_path)
    report['mode'] = (args.live_base + ' live' if args.live_key_file else
                      'Mistral official live (synthetic prompts)' if args.argument[:1] == ['live'] else
                      'URLProtocol fixtures (no external calls)')
    (args.output / 'results.json').write_text(json.dumps(report, ensure_ascii=False, indent=2))
    raise SystemExit(run.returncode)


if __name__ == '__main__':
    main()
