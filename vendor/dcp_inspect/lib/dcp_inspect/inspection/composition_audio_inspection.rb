# frozen_string_literal: true
require_relative 'composition_audio'

module DcpInspect
  module Inspection
    class Runtime
      module CompositionAudioInspection
        def main_sound_window(path, meta, entry, duration, edit_rate, timing_valid)
          return { skipped: 'invalid CPL playback interval' } unless timing_valid
          return { skipped: 'asset is unavailable or not PCM' } unless meta && meta['EssenceType'] == MStr::Audio
          return { skipped: 'encrypted PCM requires a key' } if meta['EncryptedEssence'] == 'Yes'
          return { skipped: 'PCM encryption status is unknown' } unless meta['EncryptedEssence'] == 'No'

          header = nil
          if meta['ChannelFormat'] == '6'
            header = (@mca_headers[path] ||= begin
              output, _error, status = Open3.capture3('asdcp-info', '-H', path)
              status.success? ? output : ''
            end)
          end
          layout = PcmLayout.resolve(meta, header)
          return layout if layout[:skipped]

          rate = Timing.rate(meta['AudioSamplingRate'])
          container = Timing.units(meta['ContainerDuration'])
          unless rate && [48_000, 96_000].include?(rate) && edit_rate &&
              edit_rate == Timing.rate(meta['EditRate'] || meta['SampleRate']) && (rate / edit_rate).denominator == 1 &&
              meta['QuantizationBits'] == '24' && container && entry + duration <= container
            return { skipped: 'unsupported/inconsistent PCM geometry or playback window' }
          end
          { segment: { path: path, entry: entry, duration: duration, samples_per_frame: (rate / edit_rate).to_i,
                       channels: Timing.units(meta['ChannelCount']), sample_rate: rate.to_i }, layout: layout }
        rescue SystemCallError => error
          { error: error.message }
        end

        def composition_audio_measurement(reel_windows, timing_valid, cache)
          return { skipped: 'invalid CPL timeline' } unless timing_valid
          return { skipped: 'composition contains no MainSound timeline' } if reel_windows.empty?
          unless reel_windows.all? { |windows| windows.size == 1 }
            return { skipped: 'every reel must have exactly one MainSound' }
          end

          measurement = programme_measurement(reel_windows.map(&:first), 'Composition MainSound', cache)
          measurement.merge(scope: 'Continuous CPL MainSound programme channels only; IAB not rendered')
        end

        def programme_measurement(windows, label, cache)
          unavailable = windows.find { |window| window[:skipped] || window[:error] }
          return unavailable if unavailable
          if windows.size == 1
            return cache[windows.first] ||= measure_pcm_windows(windows, label)
          end
          measure_pcm_windows(windows, label)
        end

        def measure_pcm_windows(windows, label)
          segments = windows.map { |window| window[:segment] }
          layout = windows.first[:layout]
          same_map = windows.all? { |window| window[:layout][:map] == layout[:map] }
          formats = segments.map { |segment| segment.values_at(:channels, :sample_rate) }
          unless same_map && formats.uniq.one?
            return { skipped: 'PCM format/programme mapping changes across reels' }
          end
          layout = layout.merge(source: windows.map { |w| w[:layout][:source] }.uniq.join('; '))
          samples = segments.sum { |s| s[:duration] * s[:samples_per_frame] }
          seconds = Rational(samples, segments.first[:sample_rate])
          return { skipped: 'shorter than the 400 ms integrated-loudness gate' } if seconds < Rational(2, 5)

          last_percent = -1
          text = CompositionAudio.measure(segments, layout) do |written, total|
            percent = written * 100 / total
            if percent != last_percent
              current_seconds = seconds * written / total
              if tfs_dashboard
                tfs_dashboard.report_audio_progress(label: label, percent: percent, current: current_seconds, total: seconds)
              else
                @logger.cr audio_progress_line(label, percent, current_seconds, seconds)
              end
              last_percent = percent
            end
          end
          stats = parse_ffmpeg_audio_analysis(text)
          unless stats[:integrated_lufs] && stats[:lra_lu] && stats[:true_peak_dbfs] && stats.dig(:pk_lev_db, :overall)
            raise CompositionAudio::Error, 'ffmpeg returned incomplete programme measurements'
          end
          @logger.info "#{label}: Audio analysis: Done"
          stats.merge(channel_mapping: layout, reels: segments.size, samples: samples)
        rescue CompositionAudio::Error, SystemCallError => error
          { error: error.message }
        end

        def programme_levels(stats)
          return 'silent' if stats[:silent]

          format('%.1f LUFS integrated, LRA %.1f LU, true peak %s dBTP',
            stats[:integrated_lufs], stats[:lra_lu], stats[:true_peak_dbfs])
        end

        def reel_audio_report(stats)
          return "Reel programme loudness not measured: #{stats[:skipped]}" if stats[:skipped]
          return "Reel programme loudness failed: #{stats[:error]}" if stats[:error]

          text = "Reel programme loudness: #{programme_levels(stats)}"
          peaks = stats.dig(:pk_lev_db, :channels)
          text += ", sample peak #{stats.dig(:pk_lev_db, :overall)} dBFS #{bars(peaks)}" unless stats[:silent] || peaks.empty?
          text
        end

        def record_composition_audio(measurement, cpl_id, report, errors, hints, inspection_run, cpl_model)
          if measurement[:skipped]
            message, status = "Composition MainSound loudness not measured: #{measurement[:skipped]}", :skipped
            hints << "CPL #{cpl_id}: #{message}"
          elsif measurement[:error]
            message, status = "Composition MainSound loudness failed: #{measurement[:error]}", :error
            errors << "CPL #{cpl_id}: #{message}"
          else
            message, status = "Composition MainSound: #{programme_levels(measurement)}. #{measurement[:scope]}. Mapping: #{measurement[:channel_mapping][:source]}", :info
          end
          report << message
          inspection_run.add_check(cpl_model, :composition_audio, status, message, measurement) if cpl_model
          status == :error
        end

        def bars(list)
          level = '█▇▆▅▄▃▂▁'
          '|' + list.map do |value|
            if value == '-inf'
              '.'
            else
              magnitude = value.to_f.abs
              level_index = magnitude.zero? ? 0 : Math.log2(magnitude).to_i.abs.clamp(0, level.size - 1)
              level[level_index]
            end
          end.join('|') + '|'
        end

        def audio_loudness_state(integrated_lufs)
          { status: integrated_lufs ? 'MEASURED' : 'UNKNOWN', role: :info, delta: nil }
        end

        def audio_silent?(stats)
          peak = stats.dig(:pk_lev_db, :overall)
          rms = stats.dig(:rms_lev_db, :overall)
          peak == '-inf' && (rms.nil? || rms == '-inf')
        end

        def parse_ffmpeg_audio_analysis(stderr)
          stats = {
            integrated_lufs: nil,
            lra_lu: nil,
            true_peak_dbfs: nil,
            pk_lev_db: { overall: nil, channels: [] },
            rms_lev_db: { overall: nil, channels: [] }
          }
          in_ebur_summary = false
          astats_channel = nil

          stderr.to_s.each_line do |line|
            in_ebur_summary = true if line.include?('Summary:') && line.include?('Parsed_ebur128')
            if in_ebur_summary && line =~ /^\s*I:\s+(-?\d+(?:\.\d+)?)\s+LUFS/
              stats[:integrated_lufs] = Regexp.last_match(1).to_f
              next
            end
            if in_ebur_summary && line =~ /^\s*LRA:\s+(-?\d+(?:\.\d+)?)\s+LU/
              stats[:lra_lu] = Regexp.last_match(1).to_f
              next
            end
            if in_ebur_summary && line =~ /^\s*Peak:\s+(-?\d+(?:\.\d+)?|-inf)\s+dBFS/
              stats[:true_peak_dbfs] = Regexp.last_match(1)
              next
            end

            if line =~ /Parsed_astats_.*Channel:\s+(\d+)/
              astats_channel = Regexp.last_match(1).to_i
            elsif line =~ /Parsed_astats_.*Overall/
              astats_channel = :overall
            elsif line =~ /Parsed_astats_.*Peak level dB:\s+(-?\d+(?:\.\d+)?|-inf)/
              value = Regexp.last_match(1)
              if astats_channel == :overall
                stats[:pk_lev_db][:overall] = value
              elsif astats_channel
                stats[:pk_lev_db][:channels][astats_channel - 1] = value
              end
            elsif line =~ /Parsed_astats_.*RMS level dB:\s+(-?\d+(?:\.\d+)?|-inf)/
              value = Regexp.last_match(1)
              if astats_channel == :overall
                stats[:rms_lev_db][:overall] = value
              elsif astats_channel
                stats[:rms_lev_db][:channels][astats_channel - 1] = value
              end
            end
          end

          if audio_silent?(stats)
            stats.merge!(silent: true, status: 'SILENT', role: :muted, delta: nil)
          else
            stats.merge!(audio_loudness_state(stats[:integrated_lufs]))
          end
          stats
        end

        def audio_progress_line(label, percent, current_seconds, total_seconds)
          current = format_duration_short(current_seconds)
          total = format_duration_short(total_seconds)
          "#{label}: Audio analysis: #{percent}% #{current}/#{total}"
        end
      end
    end
  end
end
