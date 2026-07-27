defmodule Regc.Oci.RFC3339 do
  @moduledoc false

  @timestamp ~r/\A(\d{4})-(\d{2})-(\d{2})[Tt](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:[Zz]|[+-]\d{2}:\d{2})\z/
  @offset ~r/([+-])(\d{2}):(\d{2})\z/
  @leap_second_dates MapSet.new([
                       "1972-06-30",
                       "1972-12-31",
                       "1973-12-31",
                       "1974-12-31",
                       "1975-12-31",
                       "1976-12-31",
                       "1977-12-31",
                       "1978-12-31",
                       "1979-12-31",
                       "1981-06-30",
                       "1982-06-30",
                       "1983-06-30",
                       "1985-06-30",
                       "1987-12-31",
                       "1989-12-31",
                       "1990-12-31",
                       "1992-06-30",
                       "1993-06-30",
                       "1994-06-30",
                       "1995-12-31",
                       "1997-06-30",
                       "1998-12-31",
                       "2005-12-31",
                       "2008-12-31",
                       "2012-06-30",
                       "2015-06-30",
                       "2016-12-31"
                     ])

  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value) do
    case Regex.run(@timestamp, value) do
      [_, year, month, day, hour, minute, second] ->
        with {:ok, date} <-
               Date.new(
                 String.to_integer(year),
                 String.to_integer(month),
                 String.to_integer(day)
               ),
             hour = String.to_integer(hour),
             minute = String.to_integer(minute),
             second = String.to_integer(second),
             true <- hour <= 23 and minute <= 59,
             {:ok, offset_seconds} <- offset_seconds(value),
             true <-
               valid_second?(
                 second,
                 date,
                 hour,
                 minute,
                 offset_seconds
               ) do
          true
        else
          _invalid -> false
        end

      _other ->
        false
    end
  end

  def valid?(_value), do: false

  defp offset_seconds(value) do
    case Regex.run(@offset, value) do
      nil ->
        {:ok, 0}

      [_, sign, offset_hour, offset_minute] ->
        hour = String.to_integer(offset_hour)
        minute = String.to_integer(offset_minute)

        if hour <= 23 and minute <= 59 do
          seconds = (hour * 60 + minute) * 60
          {:ok, if(sign == "-", do: -seconds, else: seconds)}
        else
          :error
        end
    end
  end

  defp valid_second?(second, _date, _hour, _minute, _offset_seconds)
       when second in 0..59,
       do: true

  defp valid_second?(60, date, hour, minute, offset_seconds) do
    {:ok, time} = Time.new(hour, minute, 59)
    {:ok, local_time} = NaiveDateTime.new(date, time)
    utc_time = NaiveDateTime.add(local_time, -offset_seconds, :second)
    utc_date = NaiveDateTime.to_date(utc_time)

    utc_time.hour == 23 and utc_time.minute == 59 and
      MapSet.member?(@leap_second_dates, Date.to_iso8601(utc_date))
  end

  defp valid_second?(_second, _date, _hour, _minute, _offset_seconds),
    do: false
end
