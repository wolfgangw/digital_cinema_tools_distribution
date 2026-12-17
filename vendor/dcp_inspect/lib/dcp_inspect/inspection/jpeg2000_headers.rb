# frozen_string_literal: true
require_relative 'mxf_essence'
require_relative 'timing'

module DcpInspect
  module Inspection
    # Cinema header checks adapted from browser jpeg2000-codestream-scan.js.
    # See BROWSER_BACKPORT_LICENSE. Compressed packet bodies are never decoded.
    module Jpeg2000Headers
      class Error < StandardError; end
      SIZ_FIELDS = %w[Rsize Xsize Ysize XOsize YOsize XTsize YTsize XTOsize YTOsize].freeze
      CODING_PROFILES = {
        '060e2b34040101090401020203010103' => 3,
        '060e2b34040101090401020203010104' => 4,
        '060e2b340401010d0e16020203010103' => :phfr
      }.freeze
      MAIN_HEADER_MARKERS = [0xff51, 0xff52, 0xff53, 0xff55, 0xff57, 0xff5c, 0xff5d, 0xff5f, 0xff63].freeze
      FORBIDDEN_MARKERS = { 0xff5e => 'RGN', 0xff60 => 'PPM', 0xff61 => 'PPT' }.freeze
      module_function
      def read(io, count, limit)
        raise Error, 'JPEG2000 marker extends beyond the codestream' if count < 0 || io.pos + count > limit
        bytes = io.read(count)
        raise Error, 'Truncated JPEG2000 marker' unless bytes && bytes.bytesize == count
        bytes
      end
      def u16(bytes, offset = 0) = bytes.byteslice(offset, 2)&.unpack1('n')
      def u32(bytes, offset = 0) = bytes.byteslice(offset, 4)&.unpack1('N')

      # T.800 A.7.3: each PLT segment ends on a complete packet length.
      # Only the total is needed here; packet bodies are skipped at SOD.
      def plt_bytes(bytes, indices, limit)
        raise Error, 'PLT segment lacks a packet length' if bytes.size < 2
        index = bytes.getbyte(0)
        raise Error, "Duplicate PLT index #{index} in tile-part header" if indices[index]
        indices[index] = true
        total = length = 0
        (1...bytes.size).each do |i|
          byte = bytes.getbyte(i)
          length = (length << 7) | (byte & 127)
          raise Error, 'PLT packet length exceeds tile-part length' if length > limit
          if byte < 128
            total += length
            length = 0
          end
        end
        raise Error, 'PLT segment ends with an incomplete packet length' if bytes.getbyte(-1) >= 128
        total
      end

      def inspect_frame(io, start, size, descriptor = {})
        limit = start + size
        io.seek(start)
        raise Error, 'Missing JPEG2000 SOC' unless read(io, 2, limit) == "\xff\x4f".b
        segments, tiles, errors = Hash.new { |h, k| h[k] = [] }, [], []
        tile_end = nil
        plt_indices = {}
        plt_total = 0
        ended = false
        markers = 0
        while io.pos < limit
          markers += 1
          raise Error, 'JPEG2000 header marker count exceeds inspection limit' if markers > 16_384
          offset = io.pos
          marker = u16(read(io, 2, tile_end || limit))
          raise Error, 'SIZ must immediately follow SOC' if markers == 1 && marker != 0xff51
          if marker == 0xffd9
            raise Error, 'EOC before tile-part SOD' if tile_end
            ended = true
            errors << 'Bytes follow JPEG2000 EOC' unless io.pos == limit
            break
          end
          if marker == 0xff93
            raise Error, 'SOD without a bounded SOT tile part' unless tile_end && tile_end >= io.pos
            errors << 'PLT packet lengths exceed tile-part payload' if plt_total > tile_end - io.pos
            io.seek(tile_end)
            tile_end = nil
            next
          end
          raise Error, "Invalid JPEG2000 marker 0x#{marker.to_s(16)}" unless marker.between?(0xff01, 0xfffe)
          raise Error, 'Expected SOT or EOC after tile-part data' if !tiles.empty? && !tile_end && marker != 0xff90
          raise Error, 'Unexpected SOC, SOP or EPH in JPEG2000 header' if [0xff4f, 0xff91, 0xff92].include?(marker)
          next if (0xff30..0xff3f).cover?(marker) # Extension markers without a length field.
          length = u16(read(io, 2, tile_end || limit))
          raise Error, 'Invalid marker segment length' unless length >= 2
          bytes = read(io, length - 2, tile_end || limit)
          if marker == 0xff90
            raise Error, 'Nested SOT before SOD' if tile_end
            raise Error, 'Invalid SOT segment length' unless bytes.size == 8
            tile, span, part, parts = bytes.unpack('nNCC')
            raise Error, 'Invalid or unbounded SOT tile-part length' if span < 14 || offset + span > limit
            tile_end = offset + span
            tiles << { tile: tile, length: span, part: part, parts: parts }
            plt_indices.clear
            plt_total = 0
          elsif FORBIDDEN_MARKERS.key?(marker)
            errors << "Cinema JPEG2000 forbids #{FORBIDDEN_MARKERS[marker]} in the #{tile_end ? 'tile-part' : 'main'} header"
          elsif marker == 0xff58
            if tile_end
              plt_total += plt_bytes(bytes, plt_indices, tiles.last[:length])
            else
              errors << 'PLT is permitted only in a tile-part header'
            end
          elsif marker == 0xff64
            errors << 'Invalid COM marker length or registration' if bytes.size < 2 || u16(bytes) > 1
          elsif MAIN_HEADER_MARKERS.include?(marker)
            if tile_end
              errors << "Cinema tile-part header contains main-header marker 0x#{marker.to_s(16)}"
            else
              segments[marker] << bytes
            end
          elsif (0xff66..0xff69).cover?(marker)
            errors << "Cinema JPEG2000 disallows error-protection marker 0x#{marker.to_s(16)}"
          end
        end
        errors << 'Missing JPEG2000 EOC' unless ended
        raise Error, 'Missing or repeated SIZ/COD/QCD marker' unless [0xff51, 0xff52, 0xff5c].all? { |m| segments[m].size == 1 }
        siz, cod, qcd = segments[0xff51].first, segments[0xff52].first, segments[0xff5c].first
        raise Error, 'Truncated SIZ/COD/QCD marker' if siz.size < 36 || cod.size < 10 || qcd.empty?
        profile = u16(siz)
        xs, ys, xo, yo, xt, yt, xto, yto = siz.byteslice(2, 32).unpack('N8')
        components = u16(siz, 34)
        raise Error, 'Invalid SIZ component count/length' unless components > 0 && siz.size == 36 + 3 * components
        raise Error, 'Invalid SIZ dimensions or tile size' unless xs > xo && ys > yo && xt > 0 && yt > 0 && xs > xto && ys > yto
        width, height = xs - xo, ys - yo
        siz_fields = SIZ_FIELDS.zip([profile, xs, ys, xo, yo, xt, yt, xto, yto]).to_h
        siz_fields.each do |field, observed|
          next unless descriptor.key?(field)
          declared = Timing.units(descriptor[field])
          unless declared == observed
            errors << "MXF JPEG2000 descriptor #{field}=#{descriptor[field].inspect} differs from essence SIZ #{field}=#{observed}"
          end
        end
        four_k = width > 2048 || height > 1080
        expected_parts = four_k ? 6 : 3
        errors << "DCI cinema SIZ profile must be #{four_k ? 4 : 3}; found #{profile}" unless profile == (four_k ? 4 : 3)
        errors << 'Cinema dimensions/origins exceed the profile' unless width <= (four_k ? 4096 : 2048) && height <= (four_k ? 2160 : 1080) && [xo, yo, xto, yto].all?(&:zero?)
        errors << 'Cinema JPEG2000 must use one tile' unless (xs - xto + xt - 1) / xt * ((ys - yto + yt - 1) / yt) == 1
        errors << 'Cinema JPEG2000 requires three unsigned 12-bit, unsubsampled components' unless components == 3 && siz.byteslice(36..).bytes.each_slice(3).all? { |values| values == [11, 1, 1] }
        if descriptor['StoredWidth'] && descriptor['StoredHeight']
          errors << 'SIZ dimensions differ from MXF picture descriptor' unless width == Timing.units(descriptor['StoredWidth']) && height == Timing.units(descriptor['StoredHeight'])
        end
        levels = cod.getbyte(5)
        # T.800 Table A.46 and DCI DCSS 4.3.3: every component of every image of a
        # distribution has the same number of wavelet transform levels. The
        # descriptor values are compared across the reels of a composition.
        if descriptor.key?('DecompositionLevels') && Timing.units(descriptor['DecompositionLevels']) != levels
          errors << "MXF JPEG2000 descriptor DecompositionLevels=#{descriptor['DecompositionLevels'].inspect} differs from essence COD levels=#{levels}"
        end
        errors << 'COD must declare one quality layer' unless u16(cod, 2) == 1
        # T.800 (2019), Table A.46 and footnote 1: DCPs use the 9-7 filter in COD and COC.
        errors << 'COD must declare the 9-7 irreversible wavelet transform' unless cod.getbyte(9).zero?
        errors << 'COD requires 32x32 codeblocks with zero coding-style flags' unless cod.byteslice(6, 3).bytes == [3, 3, 0]
        errors << 'COD declares invalid cinema coding parameters/precincts' unless
          levels.between?(four_k ? 1 : 0, four_k ? 6 : 5) && [0, 1].include?(cod.getbyte(4)) &&
          cod.getbyte(0) & 1 == 1 && cod.getbyte(0) & ~7 == 0 && cod.byteslice(10..).bytes == [0x77] + [0x88] * levels
        # SMPTE ST 429-2:2023 10.3.3 (10.2.2 in :2011 to :2020): 5 wavelet transform
        # levels for 2K and 6 for 4K picture essence. Interop keeps the range above.
        if descriptor['Label Set Type'] == 'SMPTE' && levels != (four_k ? 6 : 5)
          errors << "SMPTE ST 429-2:2023 §10.3.3 requires #{four_k ? '6 decomposition levels for 4K' : '5 decomposition levels for 2K'}; found #{levels}"
        end
        # In a three-component cinema stream, Ccoc occupies one byte, followed
        # by Scoc and the component's decomposition level count.
        if components == 3
          segments[0xff53].each do |coc|
            if coc.bytesize < 7 || coc.getbyte(0) >= components
              errors << 'Invalid cinema COC component index or segment length'
              next
            end
            if coc.getbyte(2) != levels
              errors << "JPEG2000 COC component #{coc.getbyte(0)} declares #{coc.getbyte(2)} decomposition levels; COD declares #{levels}"
            end
            unless coc.getbyte(6).zero?
              errors << "JPEG2000 COC component #{coc.getbyte(0)} must declare the 9-7 irreversible wavelet transform; found #{coc.getbyte(6)}"
            end
          end
        end
        errors << 'QCD guard bits do not match cinema resolution' unless qcd.getbyte(0) >> 5 == (four_k ? 2 : 1)
        ordered_parts = tiles.size == expected_parts && tiles.each_with_index.all? { |tile, index| tile[:tile].zero? && tile[:part] == index && [0, expected_parts].include?(tile[:parts]) }
        errors << "Cinema requires #{expected_parts} ordered tile parts" unless ordered_parts
        if four_k
          expected = [[0, 0, 1, levels, 3, 4], [levels, 0, 1, levels + 1, 3, 4]].map { |entry| entry.pack('CCnCCC') }.join
          # T.800 Table A.46 lists progression order CPRL for Rsiz 4 as well as the POC.
          valid_poc = segments[0xff5f] == [expected]
          cod_cprl = cod.getbyte(1) == 4
          errors << '4K requires the two cinema CPRL progressions in one POC' unless valid_poc
          errors << '4K requires CPRL progression in COD' unless cod_cprl
          cinema_progression = cod_cprl && valid_poc
        else
          cinema_progression = cod.getbyte(1) == 4 && segments[0xff5f].empty?
          errors << '2K requires CPRL progression and no POC' unless cinema_progression
        end
        # Component overrides still have fields outside this inspection's scope.
        overrides = [0xff53, 0xff5d].select { |m| segments[m].any? }
        tlm = segments[0xff55]
        entries = []
        tlm.each_with_index do |bytes, index|
          raise Error, 'Truncated/non-sequential TLM' if bytes.size < 2 || bytes.getbyte(0) != index
          flags = bytes.getbyte(1)
          tile_bytes, length_bytes = (flags >> 4) & 3, flags & 0x40 == 0 ? 2 : 4
          raise Error, 'Invalid TLM flags/entry length' if tile_bytes == 3 || flags & 0x8f != 0 || (bytes.size - 2) % (tile_bytes + length_bytes) != 0
          bytes.byteslice(2..).bytes.each_slice(tile_bytes + length_bytes) do |row|
            tile = row.take(tile_bytes).reduce(0) { |n, byte| (n << 8) | byte }
            span = row.drop(tile_bytes).reduce(0) { |n, byte| (n << 8) | byte }
            entries << [tile, span]
          end
        end
        errors << 'TLM is missing or disagrees with SOT tile-part lengths' unless tlm.any? && entries == tiles.map { |tile| [tile[:tile], tile[:length]] }
        component_bytes = tiles.first(3).map { |tile| tile[:length] } if components == 3 && ordered_parts && cinema_progression
        { errors: errors, unchecked_overrides: overrides, width: width, height: height, profile: profile,
          component_transform: cod.getbyte(4), component_bytes: component_bytes,
          components: components, decomposition_levels: levels, tile_parts: tiles.size, siz: siz_fields }
      end

      # In stereo, one composition edit unit contains two eye codestreams.
      def codestream_rate(descriptor)
        edit = Timing.rate(descriptor['EditRate'])
        edit *= 2 if edit && descriptor['EssenceType'].to_s.downcase.include?('stereoscopic')
        return edit unless descriptor['SampleRate']
        sample = Timing.rate(descriptor['SampleRate'])
        sample unless edit && edit != sample
      end

      # The coding UL identifies the P-HFR extension even though its SIZ
      # marker uses the ordinary 2K profile. An unfamiliar UL is ambiguous.
      def size_policy(descriptor, rate, rsiz: Timing.units(descriptor['Rsize']),
                      width: Timing.units(descriptor['StoredWidth']), height: Timing.units(descriptor['StoredHeight']))
        ul = descriptor['PictureEssenceCoding'].to_s.split.first
        profile = ul ? CODING_PROFILES[ul.delete('.').downcase] : rsiz
        return [nil, 'unrecognized picture coding profile'] unless [3, 4, :phfr].include?(profile)
        return [nil, 'missing, invalid or inconsistent codestream rate'] unless rate
        expected = profile == :phfr ? 3 : profile
        return [nil, 'coding label and Rsiz disagree'] if rsiz && rsiz != expected
        if width && height
          return [nil, 'profile and picture dimensions disagree'] if (width > 2048 || height > 1080) != (expected == 4)
        end
        if profile == :phfr
          stereo = descriptor['EssenceType'].to_s.downcase.include?('stereoscopic')
          edit = Timing.rate(descriptor['EditRate'])
          unless stereo && width && height && [48, 50, 60].include?(edit) && Timing.rate(descriptor['SampleRate']) == 2 * edit
            return [nil, 'P-HFR label outside documented 2K stereo format or rates']
          end
          return [:phfr, nil]
        end
        ceiling = profile == 4 ? 30 : 60
        return [nil, "codestream rate exceeds #{ceiling} fps for profile #{profile}"] if rate > ceiling
        [:cinema, nil]
      end

      def peak_limit(policy)
        { cinema: 250, phfr: 500 }[policy]
      end

      def check_sizes(header, length, descriptor, rate, unchecked, record)
        policy, reason = size_policy(descriptor, rate, rsiz: header[:profile], width: header[:width], height: header[:height])
        if reason
          unchecked << reason unless unchecked.include?(reason)
          return
        end
        frame_limit = (peak_limit(policy) * 1_000_000 / (8 * rate)).floor
        record.call("Codestream exceeds #{frame_limit} bytes at #{Timing.format_rate(rate)}", length, frame_limit) if length > frame_limit
        if policy == :phfr
          # Y is bounded by the entire frame (same 500 Mb/s ceiling).
          # With the component transform, tile parts 1 and 2 carry chroma.
          if header[:component_bytes] && header[:component_transform] == 1
            chroma = header[:component_bytes][1] + header[:component_bytes][2]
            limit = (250_000_000 / (8 * rate)).floor
            record.call("P-HFR combined chroma exceeds #{limit} bytes at #{Timing.format_rate(rate)}", chroma, limit) if chroma > limit
          else
            reason = 'P-HFR combined chroma allocation unavailable'
            unchecked << reason unless unchecked.include?(reason)
          end
          return
        end
        component_limit = (200_000_000 / (8 * rate)).floor
        return unless header[:component_bytes]
        header[:component_bytes].each_with_index do |bytes, index|
          if bytes > component_limit
            record.call("2K portion of component #{index} exceeds #{component_limit} bytes at #{Timing.format_rate(rate)}", bytes, component_limit)
          end
        end
      end

      def inspect_track(path, descriptor = {})
        result = { codestreams: 0, checked: 0, observed_decomposition_levels: [], errors: [], unchecked_size_limits: [], unchecked_overrides: [], first_header: nil,
          descriptor_fields_checked: SIZ_FIELDS.select { |field| descriptor.key?(field) },
          unchecked_descriptor_fields: SIZ_FIELDS.reject { |field| descriptor.key?(field) },
          scope: 'Plaintext JPEG2000 headers and tile-part boundaries; compressed packets/pixels unchecked' }
        issues = {}
        rate = codestream_rate(descriptor)
        record = lambda do |message, measured_bytes = nil, limit_bytes = nil|
          key = issues.key?(message) || issues.size < 100 ? message : 'Additional distinct JPEG2000 findings omitted'
          item = (issues[key] ||= { message: key, count: 0, first_codestream: result[:codestreams] })
          if measured_bytes && key == message
            item[:max_bytes] = [measured_bytes, item.fetch(:max_bytes, 0)].max
            item[:limit_bytes] = limit_bytes
          end
          item[:count] += 1; item[:last_codestream] = result[:codestreams]
        end
        MxfEssence.each_packet(path) do |io, key, offset, length|
          next unless MxfEssence.kind(key) == :jpeg2000
          result[:codestreams] += 1
          begin
            header = inspect_frame(io, offset, length, descriptor)
            result[:checked] += 1
            result[:first_header] ||= header.reject { |k, _| k == :errors }
            levels = header[:decomposition_levels]
            observed = result[:observed_decomposition_levels]
            observed << levels unless observed.include?(levels)
            if levels != observed.first
              record.call("JPEG2000 COD decomposition levels #{levels} differ from first observed value #{observed.first}")
            end
            check_sizes(header, length, descriptor, rate, result[:unchecked_size_limits], record)
            header[:errors].uniq.each { |message| record.call(message) }
            result[:unchecked_overrides] |= header[:unchecked_overrides]
          rescue Error => error
            record.call(error.message)
          end
          yield result[:codestreams] if block_given?
        end
        result[:errors] = issues.values
        if result[:codestreams].zero?
          result[:errors] << { message: 'No plaintext JPEG2000 codestreams found', count: 1 }
        end
        expected = Timing.units(descriptor['ContainerDuration'])
        expected *= 2 if expected && descriptor['EssenceType'].to_s.downcase.include?('stereoscopic')
        if expected && expected != result[:codestreams]
          result[:errors] << { message: "MXF declares #{expected} codestreams; found #{result[:codestreams]}", count: 1 }
        end
        result
      rescue MxfEssence::Error, SystemCallError => error
        result[:errors] = issues.values + [{ message: error.message, count: 1 }]
        result
      end
    end
  end
end
