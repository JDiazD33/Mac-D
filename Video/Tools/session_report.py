"""Summarize the matching diagnostic traces of a Mac D session."""

import argparse
from bisect import bisect_right
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from statistics import median
from typing import Optional


DEFAULT_MAC_TRACE = Path.home() / "Library/Application Support/MacD-Diagnostics/last-session.log"
FrameTimestamp = tuple[int, Fraction]


@dataclass(frozen=True)
class Event:
    uptime_ns: int
    stage: Optional[str]
    end: Optional[str]
    pts: Optional[FrameTimestamp]
    first_frame_ns: Optional[int] = None


def read_trace(path: Path, side: str) -> tuple[str, list[Event]]:
    session = None
    events = []
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            fields = dict(part.split("=", 1) for part in line.split())
            identifier = fields["session"]
            stage = fields.get("stage")
            end = fields.get("end")
            if fields["side"] != side or session not in (None, identifier) or bool(stage) == bool(end):
                raise ValueError
            value, scale = map(int, fields.get("pts", "0/0").split("/"))
            pts = (int(fields["epoch"]), Fraction(value, scale)) if scale > 0 else None
            first_frame_ns = int(fields["first_frame_ns"]) if end and "first_frame_ns" in fields else None
            if first_frame_ns is not None and first_frame_ns < 0:
                raise ValueError
            events.append(Event(int(fields["uptime_ns"]), stage, end, pts, first_frame_ns))
            session = identifier
        except (KeyError, ValueError):
            raise ValueError(f"Registro {side} inválido en la línea {number} de {path.name}.") from None
    if not session:
        raise ValueError(f"El registro {side} está vacío.")
    return session, events


def frame_times(events: list[Event], stage: str) -> dict[FrameTimestamp, int]:
    times = {}
    for event in events:
        if event.stage == stage and event.pts is not None:
            times[event.pts] = min(event.uptime_ns, times.get(event.pts, event.uptime_ns))
    return times


def print_stage_delay(label: str, start: dict[FrameTimestamp, int], end: dict[FrameTimestamp, int]) -> None:
    delays = [(end[pts] - start[pts]) / 1_000_000 for pts in start.keys() & end.keys() if end[pts] >= start[pts]]
    if delays:
        print(f"{label}   {median(delays):.1f} ms de mediana, {max(delays):.1f} ms de máximo ({len(delays)} cuadros)")


def print_delay_growth(label: str, host: dict[FrameTimestamp, int], client: dict[FrameTimestamp, int]) -> None:
    frames = host.keys() & client.keys()
    if len(frames) < 2:
        return
    first = min(frames, key=lambda pts: (host[pts], pts))
    # Measure elapsed time on each device before comparing the intervals.
    growth = max((client[pts] - client[first]) - (host[pts] - host[first]) for pts in frames)
    print(f"{label}   {growth / 1_000_000:.1f} ms sobre el primer cuadro común ({len(frames)} cuadros)")


def later_frame_count(frames: dict[FrameTimestamp, int], pts: FrameTimestamp) -> int:
    epoch, time = pts
    return sum(frame_epoch == epoch and frame_time > time for frame_epoch, frame_time in frames)


def report(mac: list[Event], xr: list[Event], pause_ms: int) -> None:
    captured = frame_times(mac, "captured")
    encoded = frame_times(mac, "encoded")
    send_started = frame_times(mac, "sendStarted")
    sent = frame_times(mac, "sent")
    received = frame_times(xr, "received")
    decoded = frame_times(xr, "decoded")
    presented = frame_times(xr, "presented")

    first_frame_ns = next((event.first_frame_ns for event in xr if event.first_frame_ns is not None), None)
    if first_frame_ns is None and presented:
        start = next((event.uptime_ns for event in xr if event.stage == "sessionStarted"), None)
        first_presentation = min(presented.values())
        if start is not None and first_presentation >= start:
            first_frame_ns = first_presentation - start
    if first_frame_ns is None:
        print("Primer cuadro desde Conectar   sin inicio o presentación en el registro")
    else:
        print(f"Primer cuadro desde Conectar   {first_frame_ns / 1_000_000:.0f} ms")

    print_stage_delay("Captura a cuadro codificado en la Mac", captured, encoded)
    print_stage_delay("Cuadro codificado a inicio de escritura en la Mac", encoded, send_started)
    print_stage_delay("Escritura de video en la Mac", send_started, sent)
    print_stage_delay("Recepción a cuadro decodificado en el XR", received, decoded)
    print_stage_delay("Decodificación a pantalla en el XR", decoded, presented)
    print_delay_growth("Aumento máximo de inicio de escritura a recepción", send_started, received)
    print_delay_growth("Aumento máximo de captura a presentación", captured, presented)

    captures = sorted(captured)
    presentations = sorted(presented.items(), key=lambda frame: frame[1])
    pauses = []
    covered_intervals = 0
    for (before_pts, before_ns), (after_pts, after_ns) in zip(presentations, presentations[1:]):
        if (
            before_pts not in captured or after_pts not in captured
            or before_pts[0] != after_pts[0] or before_pts >= after_pts
        ):
            continue
        covered_intervals += 1
        gap_ms = (after_ns - before_ns) / 1_000_000
        if gap_ms < pause_ms:
            continue
        index = bisect_right(captures, before_pts)
        if captures[index] < after_pts:
            pauses.append(gap_ms)
    if covered_intervals:
        print(
            f"Pausas de al menos {pause_ms} ms con capturas intermedias   "
            f"{len(pauses)} ({covered_intervals} intervalos medidos)"
        )
        incomplete_intervals = len(presentations) - 1 - covered_intervals
        if incomplete_intervals:
            print(f"Intervalos sin PTS comparables en ambos registros   {incomplete_intervals}")
    else:
        print("Pausas   sin intervalos con captura y presentación en ambos registros")
    if pauses:
        print(f"Pausa mayor observada   {max(pauses):.0f} ms")

    xr_end = next((event for event in xr if event.end), None)
    if xr_end is not None and presentations:
        last_pts, last_ns = presentations[-1]
        if xr_end.uptime_ns >= last_ns:
            terminal_ms = (xr_end.uptime_ns - last_ns) / 1_000_000
            print(f"Último cuadro nuevo a cierre en el XR   {terminal_ms:.0f} ms")
            if terminal_ms >= pause_ms:
                later_captures = later_frame_count(captured, last_pts)
                capture_evidence = f"{later_captures} capturados en la Mac"
                if not later_captures and last_pts not in captured:
                    capture_evidence = "captura de la Mac sin cobertura para ese PTS"
                print(
                    "Cuadros posteriores registrados   "
                    f"{capture_evidence}, "
                    f"{later_frame_count(received, last_pts)} recibidos y "
                    f"{later_frame_count(decoded, last_pts)} decodificados en el XR"
                )

    print("Cierre en la Mac   " + next((event.end for event in mac if event.end), "sin registro"))
    print("Cierre en el XR    " + (xr_end.end if xr_end is not None else "sin registro"))


def main() -> None:
    parser = argparse.ArgumentParser(description="Compara los registros de una misma sesión de Mac D.")
    parser.add_argument("xr", type=Path, help="archivo last-session.log extraído del iPhone")
    parser.add_argument("--mac", type=Path, default=DEFAULT_MAC_TRACE, help="archivo de diagnóstico de la Mac")
    parser.add_argument("--pause-ms", type=int, default=250, help="duración mínima para contar una pausa")
    args = parser.parse_args()
    if args.pause_ms < 1:
        parser.error("--pause-ms debe ser mayor que cero")

    try:
        mac_id, mac = read_trace(args.mac, "host")
        xr_id, xr = read_trace(args.xr, "client")
        if mac_id != xr_id:
            raise ValueError("Extrae los dos registros de la misma sesión de Mac D.")
    except (OSError, ValueError) as error:
        parser.error(str(error))

    print(f"Sesión {mac_id}")
    report(mac, xr, args.pause_ms)


if __name__ == "__main__":
    main()
