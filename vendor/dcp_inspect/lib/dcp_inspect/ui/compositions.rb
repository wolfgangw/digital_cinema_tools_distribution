# frozen_string_literal: true

module DcpInspect
  module UI
    module Compositions
      private

      def composition_summary_text(cpl)
        title = cpl.title || cpl.annotation || compact_path(cpl.path)
        "#{colorize(short_id(cpl.id), :info)}  #{status_token(cpl)}  #{title}"
      end

      # Each wrapped row belongs to its source node, including continuation
      # lines. A section key is local to the composition, never the MXF.
      def composition_details(cpl, width)
        lines = []
        add = lambda do |subject, text, key = nil|
          next if text.to_s.strip.empty?

          prefix = subject.is_a?(Model::ReelAsset) ? '      ' : '  '
          prefix += @closed_sections[key] ? '▸ ' : '▾ ' if key
          prefix = '' if width <= display_width(prefix) + 3
          wrap_detail(text, width - display_width(prefix)).each_with_index do |part, index|
            remember_panel_row(:compositions, subject: subject, toggle: key && :section, key: key)
            indent = index.zero? ? prefix : ' ' * display_width(prefix)
            lines << indent + part
          end
        end

        summary = cpl.summary_details || {}
        title = cpl.title || cpl.annotation || compact_path(cpl.path)
        add.call(cpl, title) if display_width(composition_summary_text(cpl)) + 4 > width
        state = { pending: @finished_at ? 'unchecked' : 'checks pending', complete: 'complete',
                  incomplete: 'incomplete', external: 'external assets required', warning: 'composition warning' }
        naming = cpl.checks.find { |check| check.kind == :naming }
        claim = naming&.details&.dig(:claims, :package_type)
        formats = [cpl.type && "CPL #{cpl.type}"]
        formats << "assets #{summary[:type]}" if summary[:type] && cpl.type != summary[:type]
        add.call(cpl, [*formats, cpl.content_kind, cpl.language, claim && "title claims #{claim}",
                       summary[:crypto], state.fetch(cpl.completeness_status)].compact.uniq.reject { |v| v == '[Empty]' }.join('  '))
        add.call(cpl, signature_schema_label(cpl))
        add.call(cpl, [summary[:duration], summary[:edit_rate], "#{cpl.reels.size} reel#{plural_suffix(cpl.reels.size)}"].compact.join('  '))
        picture = summary.values_at(:spatiality, :aspect, :resolution, :picture_bitrate_avg).compact
        add.call(cpl, "Picture  #{picture.join('  ')}") if picture.any?
        add.call(cpl, summary.dig(:sound, :text))
        add.call(cpl, summary[:package_label])

        checks = cpl.checks.group_by { |check| check.details[:reel] && [check.details[:reel], check.details[:asset_id]] }
        checks.fetch(nil, []).each do |check|
          case check.kind
          when :composition_audio, :iab_reference, :dci_content_authenticator
            add.call(cpl, check.message.to_s.delete_prefix("CPL #{cpl.id}: "))
          when :markers
            markers = check.details[:markers]
            next if markers.empty?

            key = [cpl.id, :markers]
            add.call(cpl, "Markers (#{markers.size})", key)
            next if @closed_sections[key]

            rate = Inspection::Timing.rate(check.details[:edit_rate])
            markers.each do |marker|
              position = marker[:seconds] ? Inspection::Timing.format_position(Rational(marker[:seconds]), rate) : 'outside playback window or timeline unavailable'
              add.call(cpl, "  #{marker[:label]}  #{position}  (reel #{marker[:reel]}, offset #{marker[:offset]})")
            end
          end
        end

        add.call(cpl, @finished_at ? 'No reels available' : 'Reels pending') if cpl.reels.empty?
        cpl.reels.sort_by(&:number).each do |reel|
          key = [cpl.id, :reel, reel.number]
          spans = reel.assets.map { |asset| [asset.duration, asset.exact_edit_rate || asset.edit_rate] }.uniq
          frames, rate = spans.first
          span = "#{frames} frames  #{aligned_duration(frames, rate)}" if spans.one? && frames && rate
          add.call(reel, [format('R%02d', reel.number), span].compact.join('  '), key)
          next if @closed_sections[key]

          reel.assets.each do |asset|
            rate = asset.exact_edit_rate || asset.edit_rate
            entry = aligned_duration(asset.entry_point || 0, rate)
            state = asset.resolved ? 'resolved' : (@finished_at ? 'unavailable' : 'pending')
            marker = current_reel_asset?(asset) && !@finished_at ? '▶ ' : ''
            add.call(asset, "#{marker}#{asset.kind}  #{short_id(asset.id)}  Entry #{entry}  #{state}")
            if spans.size > 1 || !summary[:edit_rate]
              add.call(asset, "Duration #{asset.duration} frames  #{aligned_duration(asset.duration, rate)}")
            end
            details = asset.details
            details = 'Detailed checks unavailable' if @finished_at && details == 'CPL reference parsed; detailed checks pending'
            results = checks.fetch([reel.number, asset.id], [])
            interop = results.any? { |check| check.kind == :subtitles && check.details.dig(:summary, :format) == 'Interop' }
            add.call(asset, "Track  #{details}") unless interop || details.to_s.empty?
            results.each do |check|
              add.call(asset, track_result(check))
            end
          end
        end
        lines
      end

      def track_result(check)
        case check.kind
        when :jpeg2000, :iab
          check.details[:summary] || check.message
        when :subtitles
          summary = check.details[:summary]
          return check.message if summary.empty?

          resources = summary[:resources].size
          last = summary[:last_time_out]
          format_name = summary[:format] == 'Interop' ? 'Interop DCSubtitle' : summary[:format]
          [format_name, summary[:language], "#{summary[:count]} subtitle#{plural_suffix(summary[:count])}",
           "#{resources} resource#{plural_suffix(resources)}", last && format('last TimeOut %.3f s', Rational(last)),
           "checks #{check.status}"].compact.join('  ')
        end
      end

      def wrap_detail(text, width)
        plain = strip_ansi(clean_text(text))
        return [plain] if display_width(plain) <= width

        rows = [+'']
        plain.split.each do |word|
          if display_width(rows.last) + 1 + display_width(word) <= width
            rows.last << ' ' unless rows.last.empty?
            rows.last << word
          else
            rows.pop if rows.last.empty?
            rows.concat(wrap_text(word, width))
            rows[-1] = rows.last.dup
          end
        end
        rows
      end
    end
  end
end
