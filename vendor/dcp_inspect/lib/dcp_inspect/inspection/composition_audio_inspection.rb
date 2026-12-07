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
              @logger.cr audio_progress_line(label, percent, seconds * written / total, seconds)
              last_percent = percent
            end
          end
          stats = parse_ffmpeg_audio_analysis(text)
          unless stats[:integrated_lufs] && stats[:lra_lu] && stats[:true_peak_dbfs] && stats.dig(:pk_lev_db, :overall)
            raise AudioAnalysis::Error, 'ffmpeg returned incomplete programme measurements'
          end
          @logger.info "#{label}: Audio analysis: Done"
          stats.merge(channel_mapping: layout, reels: segments.size, samples: samples)
        rescue AudioAnalysis::Error, SystemCallError => error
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
      end
    end
  end
end
