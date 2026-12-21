# frozen_string_literal: true

require "open3"

module DcpInspect
  module Inspection
    class Runtime
      module MxfTools
        extend self

        def asdcplib_version
          out, err, status = Open3.capture3("asdcp-info", "-V")
          match = "#{out}\n#{err}".match(/(\d+)\.(\d+)\.(\d+)/)
          return [0, 0, 0] unless status.success? && match

          match.captures.map(&:to_i)
        end

        def mxf_inspect(filename)
          stereo_args = []
          out, err, = run_asdcp_info(filename)
          if err =~ /EditRate and SampleRate do not match/ && err =~ /File may contain JPEG Interop stereoscopic images/
            # With 1.12.58 this is not required anymore. Keep it for backwards compat
            stereo_args = ["-3"]
            out, err, = run_asdcp_info(filename, stereo: true)
          end

          return nil if out.empty?
          if err =~ /Program stopped on error/ && (err =~ /SeekToRIP failed/ || err =~ /File open failure/)
            return nil
          end

          rows = out.split(/\n\s*/).map { |line| line.split(": ") }
          essence_type = detect_essence_type(rows.first.to_s)
          metadata = Hash[rows << ["EssenceType", essence_type]]
          if [Vocabulary::Pictures, Vocabulary::Stereoscopic_pictures].include?(essence_type)
            # Some asdcplib versions cannot use -c with non-picture essence.
            header, = Open3.capture3("asdcp-info", *stereo_args, "-H", "-c", filename, binmode: true)
            metadata["PictureEssenceCoding"] = header[/^PictureEssenceCoding: (.+)$/, 1]
            # -d prints an all-zero COD summary even when the optional ST 422
            # CodingStyleDefault property is absent. Read NL from the property itself.
            metadata.delete("DecompositionLevels")
            declared = declared_decomposition_levels(header)
            metadata["DecompositionLevels"] = declared if declared
          end
          metadata
        end

        def declared_decomposition_levels(header)
          descriptors = header.scan(/^.*\(JPEG2000PictureSubDescriptor\)\r?\n((?:[^\n]+\n)*)/n)
          return unless descriptors.size == 1

          hex = descriptors.first.first[/^ *CodingStyleDefault = ([0-9a-fA-F]+)\s*$/, 1]
          return unless hex && hex.size.even? && hex.size >= 20

          hex[10, 2].to_i(16)
        end

        private

        def run_asdcp_info(filename, stereo: false)
          args = stereo ? ["-3", "-v", "-i", "-d", "-r", filename] : ["-v", "-i", "-d", "-r", filename]
          out, err, status = Open3.capture3("asdcp-info", *args)
          [out.chomp, err, status]
        end

        def detect_essence_type(header_line)
          case header_line
          when /#{Vocabulary::Stereoscopic_pictures}/ then Vocabulary::Stereoscopic_pictures
          when /#{Vocabulary::Pictures}/ then Vocabulary::Pictures
          when /#{Vocabulary::Mpeg2}/ then Vocabulary::Mpeg2
          when /#{Vocabulary::Audio}/ then Vocabulary::Audio
          when /#{Vocabulary::Atmos}/ then Vocabulary::Atmos
          when /#{Vocabulary::Timed_text}/i then Vocabulary::Timed_text
          end
        end
      end
    end
  end
end
