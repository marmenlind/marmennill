{% if flag?(:win32) %}
  module Marmennill
    @[Link("kernel32")]
    lib Win32StdinPipe
      fun peek_named_pipe = PeekNamedPipe(
        hNamedPipe : LibC::HANDLE,
        lpBuffer : Void*,
        nBufferSize : LibC::DWORD,
        lpBytesRead : LibC::DWORD*,
        lpTotalBytesAvail : LibC::DWORD*,
        lpBytesLeftThisMessage : LibC::DWORD*,
      ) : LibC::BOOL
    end

    # Crystal's Win32 STDIN uses synchronous ReadFile when the parent keeps the
    # pipe open, which blocks the single OS thread and starves spawned LSP
    # fibers. Peeking with PeekNamedPipe lets the server loop yield while idle.
    class Win32NonBlockingStdin < IO
      include IO::Buffered

      @handle : LibC::HANDLE
      @is_pipe : Bool
      @closed : Bool

      def initialize
        @handle = LibC.GetStdHandle(LibC::STD_INPUT_HANDLE)
        @is_pipe = (@handle != LibC::INVALID_HANDLE_VALUE) &&
                   (LibC.GetFileType(@handle) == LibC::FILE_TYPE_PIPE)
        @closed = false
      end

      def closed? : Bool
        @closed
      end

      private def unbuffered_read(slice : Bytes) : Int32
        check_open
        return 0_i32 if slice.empty?
        return 0_i32 if @handle == LibC::INVALID_HANDLE_VALUE

        if @is_pipe
          loop do
            ret = Win32StdinPipe.peek_named_pipe(
              @handle,
              Pointer(Void).null,
              0_u32,
              Pointer(LibC::DWORD).null,
              out avail,
              Pointer(LibC::DWORD).null
            )
            if ret == 0
              err = WinError.value
              if err.error_broken_pipe? || err.error_pipe_not_connected? || err.error_handle_eof?
                return 0_i32
              end
              raise IO::Error.from_os_error("PeekNamedPipe", err, target: self)
            end

            if avail > 0_u32
              to_read = Math.min(slice.size.to_u32, avail)
              return read_blocking_slice(slice[0, to_read])
            end

            return 0_i32 if @closed
            sleep 5.milliseconds
          end
        else
          read_blocking_slice(slice)
        end
      end

      private def read_blocking_slice(slice : Bytes) : Int32
        ret = LibC.ReadFile(@handle, slice, slice.size.to_u32, out bytes_read, nil)
        if ret == 0
          err = WinError.value
          if err.error_broken_pipe? || err.error_pipe_not_connected? || err.error_handle_eof?
            return 0_i32
          end
          raise IO::Error.from_os_error("ReadFile", err, target: self)
        end
        bytes_read.to_i32
      end

      private def unbuffered_write(slice : Bytes) : Nil
        raise IO::Error.new("Win32NonBlockingStdin is read-only", target: self)
      end

      private def unbuffered_flush : Nil
      end

      private def unbuffered_close : Nil
        @closed = true
      end

      private def unbuffered_rewind : Nil
        raise IO::Error.new("Can't rewind Win32NonBlockingStdin", target: self)
      end
    end
  end
{% end %}
