# frozen_string_literal: true
require_relative 'timed_text'
require_relative 'timed_text_extraction'
require_relative 'xml_constraints'
require_relative 'open_captions'

module DcpInspect
  module Inspection
    class Runtime
      module SubtitleInspection
        SMPTE_SUBTITLE_SCHEMAS = {
          'http://www.smpte-ra.org/schemas/428-7/2007/DCST' => 'DCDMSubtitle-2007.xsd',
          'http://www.smpte-ra.org/schemas/428-7/2010/DCST' => 'DCDMSubtitle-2010.xsd',
          'http://www.smpte-ra.org/schemas/428-7/2014/DCST' => 'DCDMSubtitle-2014.xsd'
        }.freeze
        # Interop DCSubtitle is not namespaced; the Version attribute selects
        # the schema. TI 2504760 Rev B (2003-05-12) specifies Version 1.0,
        # Rev C (2005-03-31) Version 1.1 (2.1 and Appendix A.1 in both).
        INTEROP_SUBTITLE_SCHEMAS = {
          '1.0' => 'DCSubtitle-1.0.xsd',
          '1.1' => 'DCSubtitle-1.1.xsd'
        }.freeze
        def inspect_subtitle_document(document, path, dict, context, embedded: false, data: nil)
          expected = embedded ? 'SubtitleReel' : 'DCSubtitle'
          return { findings: [{ severity: :error, code: 'timed-text.root.invalid', message: "Expected #{expected}, got #{document.root&.name}" }], summary: {} } unless document.root&.name == expected
          resource_dict = context[:resource_dict] || dict || {}
          resources = resource_dict.group_by { |_id, relative| File.expand_path(package(relative)) }
          memberships = {}
          membership_findings = []
          pkl_ids = context[:pkl_asset_ids]&.to_h { |id| [id.to_s.downcase, true] }
          directory = File.dirname(path)
          inspection = TimedText.new(document, context) do |reference|
            if embedded
              # UUID-only filenames are the asdcplib extraction contract.
              File.join(directory, reference) if TimedText::UUID.match?(reference)
            else
              uri = URI.parse(reference)
              next nil if uri.scheme || uri.host || uri.query || uri.fragment || reference.start_with?('/')
              candidate = File.expand_path(URI::RFC2396_PARSER.unescape(uri.path), directory)
              entries = resources[candidate]
              next nil unless entries
              if context[:pkl_id] && pkl_ids && !memberships.key?(reference)
                ids = entries.map(&:first)
                listed = ids.any? { |id| pkl_ids.include?(id.to_s.downcase) }
                memberships[reference] = { reference: reference, asset_ids: ids,
                  pkl_id: context[:pkl_id], listed: listed }
                unless listed
                  membership_findings << { severity: :hint, code: 'timed-text.resource.not-in-pkl',
                    message: "Subtitle resource #{reference.inspect} (#{ids.join(', ')}) is mapped by the AssetMap but absent from CPL context PKL #{context[:pkl_id]}; players ingesting only that PKL may miss it. Availability is checked separately" }
                end
              end
              # The subtitle's declaring AssetMap may live on a linked volume.
              root = context[:resource_root] || File.realpath(@package_dir)
              real = File.realpath(candidate) if File.exist?(candidate)
              candidate if real && real.start_with?(File.join(root, ''))
            end
          end
          findings = inspection.findings + membership_findings
          # ST 428-7 timed text is UTF-8; CineCanvas permits UTF-8 and UTF-16
          if data
            XmlConstraints.findings(data, document, embedded ? :smpte : :cinecanvas).each do |severity, message|
              findings << { severity: severity, code: 'timed-text.xml-constraints', message: message }
            end
          end
          if options.schema_validate
            # Only Version 1.0 lets the attribute be omitted (Rev B Appendix
            # A.1: #IMPLIED, Rev C: #REQUIRED), so that schema is the fallback.
            version = document.root['Version']
            findings << { severity: :hint, code: 'timed-text.schema.version-missing', message: 'DCSubtitle has no Version attribute; schema-checked as Version 1.0' } unless embedded || version
            schema = embedded ? SMPTE_SUBTITLE_SCHEMAS[document.root.namespace&.href] : INTEROP_SUBTITLE_SCHEMAS[version || '1.0']
            if schema
              @schema_store.validate(document, schema).each do |error|
                findings << { severity: :error, code: 'timed-text.schema.invalid', message: error.message.strip, line: error.line }
              end
            elsif embedded
              findings << { severity: :hint, code: 'timed-text.schema.unchecked', message: "No installed subtitle schema for #{document.root.namespace&.href}; semantic/resource checks only" }
            else
              findings.concat(unknown_interop_schema_findings(document))
            end
          end
          { findings: findings, summary: inspection.summary, resource_memberships: memberships.values }
        end

        def unknown_interop_schema_findings(document)
          version = document.root['Version']
          findings = [{ severity: :hint, code: 'timed-text.schema.unchecked',
            message: "No installed schema for DCSubtitle Version #{version.inspect}; reporting schema errors common to the supported editions" }]
          # Substitute each edition on a copy so its fixed Version does not obscure
          # content diagnostics. Match the node path too: several elements can share a line.
          candidate = document.dup
          diagnostics = INTEROP_SUBTITLE_SCHEMAS.map do |edition, schema|
            candidate.root['Version'] = edition
            @schema_store.validate(candidate, schema).map { |error| [error.path, error.line, error.message.strip] }
          end
          diagnostics.reduce(:&).each do |_path, line, message|
            findings << { severity: :error, code: 'timed-text.schema.invalid', line: line,
              message: "All supported CineCanvas editions report: #{message}" }
          end
          findings
        end

        def inspect_embedded_subtitle(path, meta, dict, context)
          if meta['EncryptedEssence'] == 'Yes'
            return { findings: [{ severity: :hint, code: 'timed-text.encrypted.unchecked', message: 'Encrypted timed text: XML and resources were not inspected (no decryption key)' }], summary: {} }
          end
          TimedTextExtraction.open(path) do |xml_path, _directory|
            data = File.binread(xml_path)
            document = Nokogiri::XML(data) { |config| config.strict.nonet }
            inspect_subtitle_document(document, xml_path, dict, context, embedded: true, data: data)
          end
        rescue TimedTextExtraction::Unavailable => error
          { findings: [{ severity: :hint, code: 'timed-text.extraction.unavailable', message: error.message }], summary: {} }
        rescue TimedTextExtraction::Error, Nokogiri::XML::SyntaxError, SystemCallError => error
          { findings: [{ severity: :error, code: 'timed-text.extraction.failed', message: "Timed-text extraction/parse failed: #{error.message}" }], summary: {} }
        end

        def record_subtitle_findings(result, prefix, errors, hints, inspection_run, cpl_model)
          result[:findings].each do |finding|
            (finding[:severity] == :error ? errors : hints) << "#{prefix}: #{finding[:message]}"
          end
          failed = result[:findings].any? { |finding| finding[:severity] == :error }
          if cpl_model
            status = failed ? :error : result[:findings].any? ? :hint : :ok
            message = result[:findings].empty? ? "#{prefix}: subtitle semantics/resources checked" : "#{prefix}: #{result[:findings].map { |f| f[:message] }.join('; ')}"
            inspection_run.add_check(cpl_model, :subtitles, status, message, result)
          end
          failed
        end
      end
    end
  end
end
