# frozen_string_literal: true

require_relative 'storage'

module NVR
  # Feed a non-seekable FFmpeg pipe. For ordinary MP4 files with a trailing
  # sample index, only the index needs random access and temporary memory.
  class VideoInput
    MAX_MOOV = 16 * 1024 * 1024
    MAX_PROBES = 8
    CONTAINERS = %w[trak mdia minf stbl].freeze

    def self.each_chunk(camera, file, &sink)
      Storage.open(camera) { |source| new(source, file).stream(&sink) }
    end

    def initialize(source, file)
      @source, @file = source, file
    end

    def stream(&sink)
      index = catch(:passthrough) { relocate } if %w[mp4 mov m4v].include?(@file.ext)
      @window = nil
      return emit(0, @file.size, &sink) unless index

      emit(0, @first_data, &sink)
      0.step(index.bytesize - 1, Storage::CHUNK) { |pos| sink.call(index.byteslice(pos, Storage::CHUNK)) }
      emit(@first_data, @index_at - @first_data, &sink)
      tail = @index_at + index.bytesize
      emit(tail, @file.size - tail, &sink)
    end

    private

    def transfer(offset, length)
      return if length.zero?
      @source.read(@file.path, offset, length) do |bytes|
        length -= bytes.bytesize
        yield bytes
      end
      raise Storage::IncompleteRead, 'Incomplete video input.' unless length.zero?
    end

    def emit(offset, length, &sink)
      if @prefix && offset < @prefix.bytesize
        count = [@prefix.bytesize - offset, length].min
        sink.call(@prefix.byteslice(offset, count)) if count.positive?
        offset += count
        length -= count
        @prefix = nil if offset == @prefix.bytesize
      end
      transfer(offset, length, &sink)
    end

    # Each remote read opens a connection. Group nearby headers into one
    # bounded read, then reuse the leading bytes in the outgoing stream.
    def probe(pos)
      unless @window && pos >= @base && pos + 8 <= @base + @window.bytesize
        @probes_left -= 1
        throw :passthrough if @probes_left.negative?
        limit = @file.size < 128 * 1024 ? 4096 : 65_536
        @base = pos
        @window = ''.b
        transfer(pos, [limit, @file.size / 2, @file.size - pos].min) { |part| @window << part }
        @prefix = @window if pos.zero?
      end
      @window.byteslice(pos - @base, 8)
    end

    # Offsets are absolute in the recording for top-level boxes, relative to
    # the in-memory moov for its children.
    def header(pos, limit, index = nil)
      @boxes_left -= 1
      throw :passthrough if @boxes_left.negative? || pos + 8 > limit
      size, kind = (index ? index.byteslice(pos, 8) : probe(pos)).unpack('Na4')
      body = pos + 8
      if size == 1
        throw :passthrough if body + 8 > limit
        size = (index ? index.byteslice(body, 8) : probe(body)).unpack1('Q>')
        body += 8
      elsif size.zero?
        size = limit - pos
      end
      finish = pos + size
      throw :passthrough unless finish.between?(body, limit)
      [kind, body, finish]
    end

    def relocate
      return if @file.size < 16
      @probes_left, @boxes_left = MAX_PROBES, 65_536
      @payloads = []
      pos = top_level = 0
      while pos < @file.size
        top_level += 1
        return if top_level > 64
        kind, body, finish = header(pos, @file.size)
        case kind
        when 'mdat'
          @first_data ||= pos
          @payloads << (body...finish)
        when 'moov'
          return unless @first_data # Fast-start or fragmented MP4.
          return if @index_at || finish - pos > MAX_MOOV
          @index_at = pos
          length = finish - pos
          # A probe can include later top-level boxes. Only extract moov.
          index = String.new(capacity: length, encoding: Encoding::BINARY)
          index << @window.byteslice(pos - @base, length) if pos >= @base
        when 'ftyp', 'wide', 'free', 'skip'
          # No absolute media offsets.
        else
          return # Includes moof, sidx and unsupported private boxes.
        end
        pos = finish
      end
      return unless @index_at

      transfer(@index_at + index.bytesize, length - index.bytesize) { |part| index << part }
      kind, body, finish = header(0, length, index)
      return unless kind == 'moov' && finish == length
      # A zero length means "to EOF" only at the old location.
      index[0, 4] = [length].pack('N') if index.unpack1('N').zero?
      @entries = 0
      patch(index, body, finish, 0)
      index if @entries.positive?
    end

    # Follow the fixed sample-table hierarchy, never search arbitrary bytes
    # for box names. Do not emit a partially patched or unsupported index.
    def patch(index, pos, limit, depth)
      while pos < limit
        kind, body, finish = header(pos, limit, index)
        case kind
        when CONTAINERS[depth]
          patch(index, body, finish, depth + 1)
        when 'stco', 'co64'
          throw :passthrough unless depth == CONTAINERS.size
          patch_table(index, body, finish, kind == 'stco' ? 4 : 8)
        when 'cmov', 'mvex', 'saio', 'iloc', 'meta', 'uuid'
          throw :passthrough
        end
        pos = finish
      end
    end

    def patch_table(index, pos, limit, width)
      throw :passthrough if pos + 8 > limit
      flags, count = index.unpack('NN', offset: pos)
      pos += 8
      @entries += count
      throw :passthrough unless flags.zero? && @entries <= 1_000_000 && pos + count * width == limit
      format = width == 4 ? 'N' : 'Q>'
      count.times do
        offset = index.unpack1(format, offset: pos)
        throw :passthrough unless @payloads.any? { |range| range.cover?(offset) }
        # Media after the old index stays at its original absolute position.
        if offset < @index_at
          offset += index.bytesize
          throw :passthrough if width == 4 && offset > 0xffff_ffff
          index[pos, width] = [offset].pack(format)
        end
        pos += width
      end
    end
  end
end
