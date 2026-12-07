# frozen_string_literal: true

module DcpInspect
  module Inspection
    # Resolve declarations relative to this particular AM, before any consumer opens an asset.
    class AssetMapChunks
      attr_reader :directory, :declared_paths, :unresolved

      def initialize(root, directory, namespace, smpte, label, errors, hints)
        @directory = File.realpath(directory)
        @ns = { 'am' => namespace }
        @smpte = smpte
        @label, @errors, @hints = label, errors, hints
        @declared_paths, @unresolved, @seen_paths, @directory_entries = [], {}, {}, {}
        @volume_ok = integer(root, 'VolumeCount', expected: 1, required: true, context: label)
      end

      def resolve(asset, id)
        context = "#{@label}: Asset #{id}"
        lists = asset.xpath('am:ChunkList', @ns)
        chunks = lists.xpath('am:Chunk', @ns)
        complete = @volume_ok
        unless lists.size == 1 && chunks.size == 1
          @errors << "#{context}: Expected one ChunkList containing one Chunk, found #{lists.size} lists and #{chunks.size} chunks"
          complete = false
        end
        if chunks.size > 1
          @hints << "#{context}: Possible legacy segmented asset. Its #{chunks.size} chunks are not assembled; whole-asset checks skipped."
        end

        path = nil
        chunks.each_with_index do |chunk, i|
          location = "#{context}: Chunk #{i + 1}"
          volume = integer(chunk, 'VolumeIndex', expected: 1, context: location)
          offset = integer(chunk, 'Offset', expected: 0, context: location)
          paths = chunk.xpath('am:Path', @ns)
          if paths.size == 1 && !paths.first.text.empty?
            path = resolve_path(paths.first.text, location)
            @declared_paths << path if path && volume && @volume_ok
          else
            @errors << "#{location}: Expected one nonempty Path"
            path = nil
          end
          complete &&= volume && offset && path
          length = integer(chunk, 'Length', context: location)
          if complete && length.is_a?(Integer)
            file = File.join(@directory, path)
            actual = File.size(file) if File.file?(file)
            @errors << "#{location}: Length #{length} differs from file size #{actual} bytes" if actual && actual != length
          end
        end
        return path if complete

        @unresolved[id] = true
        nil
      end

      private

      # Return the declared value, true for an optional omission, or false on error.
      def integer(node, field, context:, expected: nil, required: false)
        elements = node.xpath("am:#{field}", @ns)
        return true if elements.empty? && !required

        text = elements.first&.text
        lexical = text.to_s.gsub(/\A[ \t\n\r]+|[ \t\n\r]+\z/, '')
        value = lexical.to_i if lexical.match?(/\A[+-]?[0-9]+\z/)
        valid = elements.size == 1 && value && (expected.nil? ? value.positive? : value == expected)
        return value if valid

        rule = expected.nil? ? 'a positive integer' : expected.to_s
        @errors << "#{context}: #{field} is #{text.inspect}. Expected #{rule}#{' or absent' unless required} (#{elements.size} elements)"
        false
      end

      def resolve_path(raw, context)
        if @smpte
          key = raw.downcase
          @errors << "#{context}: Duplicate Path #{raw.inspect} (case-insensitive)" if @seen_paths[key]
          @seen_paths[key] = true
          parts = raw.split('/', -1)
          @errors << "#{context}: Path exceeds 10 segments or 100 characters: #{raw.inspect}" if parts.size > 10 || raw.size > 100
          unless raw.match?(/\A[-._a-zA-Z0-9\/]+\z/) && !raw.start_with?('/')
            @errors << "#{context}: Invalid relative SMPTE Path #{raw.inspect}"
            return
          end
        else
          # Legacy Interop delivery media can use volume-rooted path names.
          path = raw.sub(%r{\Afile:/+}, '').sub(%r{\A/+}, '')
          parts = path.split('/', -1)
          if raw.match?(/\s/) || raw.size > 255 || path.match?(%r{[^-._/0-9A-Za-z]})
            @hints << "#{context}: Interop Path #{raw.inspect} may cause filename compatibility problems"
          end
        end

        current = @directory
        parts.each do |part|
          next if part == '.' || part.empty?
          if part == '..'
            return invalid_path(context, raw) if current == @directory
            current = File.dirname(current)
          else
            if @smpte && File.directory?(current)
              entries = @directory_entries[current] ||= Dir.children(current).to_h { |name| [name, true] }
              if !entries.key?(part) && entries.keys.any? { |name| name.casecmp?(part) }
                @errors << "#{context}: Path case differs from filesystem: #{raw.inspect}"
                return
              end
            end
            current = File.join(current, part)
            if File.symlink?(current)
              @hints << "#{context}: Symbolic link in Path #{raw.inspect}" if @smpte
              target = File.realpath(current)
              return invalid_path(context, raw) unless target == @directory || target.start_with?(@directory + File::SEPARATOR)
              current = target
            end
          end
        end
        if current == @directory || (File.exist?(current) && !File.file?(current)) || parts.last.to_s.empty? || %w[. ..].include?(parts.last)
          @errors << "#{context}: Path does not identify a regular file: #{raw.inspect}"
          return
        end
        Pathname.new(current).relative_path_from(Pathname.new(@directory)).to_s
      rescue SystemCallError => error
        @errors << "#{context}: Cannot resolve Path #{raw.inspect}: #{error.message}"
        nil
      end

      def invalid_path(context, raw)
        @errors << "#{context}: Path leaves the AssetMap directory: #{raw.inspect}"
        nil
      end
    end
  end
end
