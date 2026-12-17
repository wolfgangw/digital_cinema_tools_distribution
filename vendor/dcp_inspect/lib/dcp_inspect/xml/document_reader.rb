# frozen_string_literal: true

require "nokogiri"

module DcpInspect
  module XML
    class DocumentReader
      module RecordedSource
        attr_accessor :source_bytes
      end

      # Passes the parser's reads through and keeps the bytes. The parser stops
      # reading where it gives up, so essence files are not held in memory.
      class Recorder
        attr_reader :bytes

        def initialize(io)
          @io = io
          @bytes = String.new(encoding: Encoding::BINARY)
        end

        def read(length)
          @io.read(length)&.tap { |chunk| @bytes << chunk }
        end

        def eof?
          @io.eof?
        end
      end

      # libxml2 XML_ERR_DOCUMENT_EMPTY: the input is not XML at all (MXF, PNG, fonts).
      DOCUMENT_EMPTY = 4

      def initialize(logger:, mxf_inspector:)
        @logger = logger
        @mxf_inspector = mxf_inspector
      end

      def read_type(type, file, errors, error_status)
        document = parse(file)
        return [false, errors, error_status] unless document

        document.errors.each do |error|
          next if error.code == DOCUMENT_EMPTY

          errors << "Syntax error ❌: #{file}: #{error}"
          error_status = true
          @logger.info(errors.last)
        end
        return [false, errors, error_status] unless document.errors.empty? && document.root&.node_name == type

        [document, errors, error_status]
      end

      def xml(file)
        document = parse(file)
        document&.root ? document : false
      end

      def asset_uuid(file)
        return nil unless File.exist?(file)

        document = xml(file)
        return @mxf_inspector.call(file)&.fetch('AssetUUID', nil) unless document

        document.remove_namespaces!
        id = document.xpath('/*/Id').first&.text
        id ||= document.xpath('//SubtitleID').text
        id = document.xpath('//MetadataID').text if id.empty?
        id = id.split(':', -1).last&.strip
        id unless id.nil? || id.empty?
      end

      def namespace_prefix(document, namespace)
        prefixes = document.collect_all_namespaces_href_keys[namespace]
        prefixes&.first || 'xmlns'
      end

      private

      def parse(file)
        File.open(file, 'rb') do |io|
          recorder = Recorder.new(io)
          document = Nokogiri::XML(recorder, file)
          document.extend(RecordedSource)
          document.source_bytes = recorder.bytes.freeze
          document
        end
      rescue Nokogiri::XML::SyntaxError => error
        # libxml2 builds no document for a leading NUL (e.g. TrueType), so
        # Nokogiri raises what it otherwise collects in Document#errors.
        @logger.info "#{file}: #{error.message}" unless error.code == DOCUMENT_EMPTY
        nil
      rescue StandardError => error
        @logger.info "#{file}: #{error.message}"
        nil
      end
    end
  end
end
