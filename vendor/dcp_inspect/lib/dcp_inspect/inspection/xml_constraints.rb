# frozen_string_literal: true

module DcpInspect
  module Inspection
    # Serialization rules for DCP XML: character encoding, XML declaration,
    # Byte Order Mark, DOCTYPE, CDATA and namespace prefixes. Schema validation
    # sees none of them. Encoding, declaration and document start are read from
    # the bytes; markup and namespaces from the parsed document.
    module XmlConstraints
      STANDARD = 'SMPTE ST 429-17:2017'
      # ST 429-2:2023 §6.3 covers CPL, PKL and timed text. Their namespaces
      # also occur in editions predating ST 429-17, so flag modern rules as hints.
      PROFILES = {
        smpte: { encodings: %w[UTF-8], source: 'ST 429-2 §6.3', declaration: "#{STANDARD} §4.2" },
        assetmap: { encodings: %w[UTF-8], source: 'ST 429-9:2014 Annex A.3 or Interop AssetMap specification' },
        interop: { encodings: %w[UTF-8], source: 'Interop CPL and PKL specifications' },
        cinecanvas: { encodings: %w[UTF-8 UTF-16], source: 'CineCanvas §1.2', declaration: 'CineCanvas §§1.2–1.3' }
      }.freeze
      # The declared name is only ever compared, never used to pick a decoder.
      ENCODINGS = {
        'UTF-8' => Encoding::UTF_8, 'UTF-16BE' => Encoding::UTF_16BE, 'UTF-16LE' => Encoding::UTF_16LE,
        'UTF-32BE' => Encoding::UTF_32BE, 'UTF-32LE' => Encoding::UTF_32LE
      }.freeze
      # Longest first: the UTF-32LE mark begins with the UTF-16LE mark.
      BOMS = {
        "\x00\x00\xFE\xFF".b => 'UTF-32BE', "\xFF\xFE\x00\x00".b => 'UTF-32LE',
        "\xEF\xBB\xBF".b => 'UTF-8', "\xFE\xFF".b => 'UTF-16BE', "\xFF\xFE".b => 'UTF-16LE'
      }.freeze
      # Which of the first four bytes (else the first two) are zero.
      SIGNATURES = {
        [true, true, true, false] => 'UTF-32BE', [false, true, true, true] => 'UTF-32LE',
        [true, false] => 'UTF-16BE', [false, true] => 'UTF-16LE', [false, false] => 'UTF-8'
      }.freeze
      # A document starts with '<', or with white space if it has no XML declaration.
      FIRST_BYTES = "< \t\r\n".bytes.freeze
      S = '[ \t\r\n]'
      DECLARATION = /\A<\?xml#{S}[^?]*\?>/
      PSEUDO_ATTRIBUTES = %w[version encoding standalone].map { |name| /#{S}#{name}#{S}*=#{S}*(["'])(.*?)\1/ }.freeze

      module_function

      # Returns [severity, message] pairs. document is the parsed data.
      def findings(data, document, profile)
        rules = PROFILES.fetch(profile)
        bytes = data.b
        detected, bom, body = detect(bytes)
        findings = []
        unless detected
          findings << [:hint, 'Character encoding could not be determined from the first bytes; assuming UTF-8']
          detected = 'UTF-8'
        end
        family = detected[/\AUTF-\d+/]
        text = body.force_encoding(ENCODINGS.fetch(detected))
        unless rules[:encodings].include?(family)
          findings << [:error, "Encoded as #{detected}; #{rules[:encodings].join(' or ')} is required (#{rules[:source]})"]
        end
        if (offset = invalid_offset(text))
          at = bytes.bytesize - body.bytesize + offset
          findings << [:error, "Not valid #{detected} at byte offset #{at}: #{bytes.byteslice(at, 4).unpack('C*').map { |byte| format('%02X', byte) }.join(' ')}"]
        end
        if bom && bom != detected
          findings << [:error, "Byte Order Mark is #{bom} but the content is #{detected}"]
        elsif bom && family == 'UTF-8' && profile == :smpte
          findings << [:hint, "Byte Order Mark in a UTF-8 document (#{STANDARD} 4.3)"]
        elsif bom.nil? && family == 'UTF-16'
          findings << [:error, "#{detected} without Byte Order Mark (required by XML 1.0 §4.3.3)"]
        end
        text = text.scrub.encode(Encoding::UTF_8)
        findings.concat(declaration_findings(text, detected, profile))
        findings.concat(markup_findings(document)) if profile == :smpte
        findings
      end

      # [encoding of the content or nil, encoding of the Byte Order Mark or nil, bytes after the mark]
      def detect(bytes)
        mark, bom = BOMS.find { |signature, _name| bytes.start_with?(signature) }
        body = bytes.byteslice(mark.to_s.bytesize..)
        [sniff(body), bom, body]
      end

      # XML 1.0 Appendix F, generalized. The first character is ASCII and
      # U+0000 is not an XML character, so the zero bytes at the start give
      # the code unit width and the byte order. No guess is made otherwise.
      def sniff(body)
        head = body.byteslice(0, 4).bytes
        zero = head.map(&:zero?)
        name = SIGNATURES[zero] || SIGNATURES[zero.first(2)]
        name if FIRST_BYTES.include?(head.find(&:nonzero?))
      end

      # Byte offset of the first invalid sequence, nil for valid text
      def invalid_offset(text)
        return nil if text.valid_encoding?

        offset = 0
        text.each_char do |char|
          return offset unless char.valid_encoding?
          offset += char.bytesize
        end
      end

      def declaration_findings(text, detected, profile)
        guidance = PROFILES.fetch(profile)[:declaration]
        declaration = text[DECLARATION]
        unless declaration
          return [] unless guidance
          return [[:hint, "XML declaration is missing at the start of the document (#{guidance})"]]
        end

        version, label, standalone = PSEUDO_ATTRIBUTES.map { |pattern| declaration[pattern, 2] }
        findings = []
        findings << [:error, %(XML declaration has version #{version.inspect}, expected "1.0")] unless version == '1.0'
        family = detected[/\AUTF-\d+/]
        if label.nil?
          findings << [:hint, "XML declaration has no encoding (#{guidance})"] if guidance
        elsif !label.casecmp?(family)
          findings << [:error, "XML declaration encoding is #{label.inspect}, the content is #{detected}"]
        elsif guidance && label != family
          findings << [:hint, "XML declaration encoding #{label.inspect} is not upper case. Use #{family} for interoperability."]
        end
        if standalone == 'yes' && profile == :smpte
          findings << [:hint, %(XML declaration has standalone="yes". #{STANDARD} §4.2 permits "no" or omission.)]
        end
        findings
      end

      def markup_findings(document)
        findings = []
        prohibited = []
        if (dtd = document.internal_subset)
          prohibited << 'DOCTYPE'
          prohibited << 'ELEMENT' if dtd.children.any?(Nokogiri::XML::ElementDecl)
          prohibited << 'ATTLIST' if dtd.children.any?(Nokogiri::XML::AttributeDecl)
        end
        prohibited << 'CDATA' if document.xpath('//text()').any?(&:cdata?)
        findings << [:hint, "Prohibited #{prohibited.join(', ')} present (#{STANDARD} 4.4)"] if prohibited.any?
        # 4.5: elements of the top level namespace use the default namespace.
        # A prefix on any other namespace is appropriate.
        if (namespace = document.root&.namespace)
          prefixed = document.xpath('//*[name() != local-name()]').select { |element| element.namespace&.href == namespace.href }
          if (first = prefixed.first)
            findings << [:hint, "Prefixed elements in the top level namespace: #{prefixed.size}, first #{first.namespace.prefix}:#{first.name} (#{STANDARD} 4.5)"]
          end
        end
        findings
      end
    end
  end
end
