import Foundation

/// Fixed virtual speakers for headphones, using measured rather than panned stereo.
enum BinauralDownmix {
    static let unsupportedLayout = AppFailure(.unsupportedOperation, "Binaural headphones require a labelled 5.1, 5.1(side), or 7.1 audio track. Stereo and unknown layouts are unsupported.")
    static func channels(layout: String?, count: Int?) throws -> [String] {
        let channels: [String]
        switch (layout, count) {
        case ("5.1", 6): channels = ["FL", "FR", "FC", "LFE", "BL", "BR"]
        case ("5.1(side)", 6): channels = ["FL", "FR", "FC", "LFE", "SL", "SR"]
        case ("7.1", 8): channels = ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR"]
        default:
            throw unsupportedLayout
        }
        return channels
    }

    static func writeResponses(in directory: URL) throws {
        for (azimuth, encoded) in responses {
            guard let data = Data(base64Encoded: encoded) else { throw PreparationFailure.failed }
            try data.write(to: directory.appendingPathComponent("hrir\(azimuth).wav"), options: .atomic)
        }
    }

    static func graph(before: [String] = [], after: [String], layout: String?, count: Int?, directory: URL) throws -> String {
        let channels = try channels(layout: layout, count: count)
        var graph: [String] = []
        for channel in channels {
            let azimuth: Int
            switch channel {
            case "FL", "FR": azimuth = 30
            case "BL", "BR": azimuth = 150
            case "SL", "SR": azimuth = 90
            default: azimuth = 0
            }
            // MIT azimuth is clockwise: right measurements retain L/R; mirror for left speakers.
            let mirror = ["FL", "BL", "SL"].contains(channel) ? ",pan=stereo|c0=c1|c1=c0" : ""
            let path = directory.appendingPathComponent("hrir\(azimuth).wav").path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "'\\''")
                .replacingOccurrences(of: ":", with: "\\:")
            // Resample the 44.1 kHz FIR and preserve its integral at 48 kHz.
            graph.append("amovie=filename='\(path)',aresample=48000,volume=0.91875\(mirror)[ir\(channel)]")
        }
        graph.append("[in]" + (before + ["aresample=48000"]).joined(separator: ",") + "[signal]")
        // headphone retains LFE equally in both ears; its -3 dB/channel gain supplies summing headroom.
        let convolution = "[signal]" + channels.map { "[ir\($0)]" }.joined()
            + "headphone=map=\(channels.joined(separator: "|")):type=freq:size=1024:gain=-6:lfe=-6"
        // headphone reblocks resampled input; restore its exact sample clock before latency compensation.
        graph.append(convolution + "," + (["asetpts=N/SR/TB+STARTPTS", "alimiter=limit=0.95:level=0:latency=1"] + after).joined(separator: ",") + "[out]")
        return graph.joined(separator: ";")
    }

    // Copyright 1994 MIT Media Laboratory. Data by Bill Gardner and Keith Martin.
    // Free use requires attribution: https://sound.media.mit.edu/resources/KEMAR.html
    // Original diffuse.zip elev0/H0e{000,030,090,150}a.wav, stereo signed 16-bit LE,
    // 128 samples/ear at 44.1 kHz. Left/right symmetry and interaural timing retained.
    private static let responses: [(Int, String)] = [
        (0, "UklGRiQCAABXQVZFZm10IBAAAAABAAIARKwAABCxAgAEABAAZGF0YQACAAAFAAUAAAAAAPf/9/8ZABkA1P/U/0AAQACg/6D/fgB+AE//T//aANoA/f79/iwBLAGf/5//NBg0GPMP8w8B2wHb/RP9E+b25vY87TztGzEbMdAB0AGKDIoMxjnGOWASYBKl3aXdlgmWCfoR+hHi2OLY9Ov06x4FHgXx9vH2wfHB8WP/Y/9UAVQBFf8V/9X91f3ZANkADwMPAy/9L/1R/lH+WfxZ/ED8QPzu/+7/FAAUAAT+BP73APcAHf4d/jr9Ov1y/3L/IPog+sr4yvjr+uv6evp6+rj7uPta/Fr8rPus+y39Lf1J/0n/3f7d/pP+k/48/zz/Cv8K/2L/Yv8m/yb/N/83/1X/Vf87/zv/8v7y/pv+m/6V/pX+gf6B/of+h/5F/kX+Xf5d/rX+tf6x/rH+K/8r/0T/RP9b/1v/Rv9G/xb/Fv/r/uv+M/8z/3T/dP81/zX/Z/9n/0b/Rv99/33/s/+z/5r/mv+X/5f/r/+v/7f/t/9Z/1n/H/8f/3r/ev+2/7b/4//j/7//v/+t/63/vf+9/4//j//A/8D/x//H/+3/7f8OAA4Azv/O/63/rf/+//7/OQA5ACoAKgAWABYADwAPABsAGwDm/+b/tv+2/+v/6//5//n/3//f/wAAAAA9AD0AQgBCAFEAUQBeAF4ATABMAFkAWQBZAFkALQAtAA=="),
        (30, "UklGRiQCAABXQVZFZm10IBAAAAABAAIARKwAABCxAgAEABAAZGF0YQACAAAAAG4AAABt////owADADX////JAAAANv8BANMAAADx/gAAohUEADMw+f+p0g8AQ+/n//cFKAA67sX/qDhDALYDxP+iGl4AP1miAG0HswxX0N8FjQsb85sIyggw0av7FPGD+oL33BK090YFkfaJCQ/5Axt0BSAQ4/tF96D5dwPOAogJYQVG9F330/Xc+0cA/vpG/GD62/hzAOP85gCv/g4CVf+CA8z95/2c/4n9NwFc/Zv/sfEYAM/wQ/9m+W/+Fvnm/xL6vP/P/M/+ev0dAHD/GP/q/3z+I//x/kT/Ev2e/w78qv7F/OT/avwHAFH8LgDJ/EsArPwDAJf8vf+j/Ev/hfza/sD8W/9g/Vn/5P34/iX+XP5f/oH+df5j/m3+of5Z/hH/XP4I/2j+W/+Q/hn/Fv/1/nz/KP9z/wUAVf++/1D/yP87/0D/Of/s/kL/Sv8//0H/If88/w//qP/t/qH/Df9v/yH/df8j/+3/Pv94ACz/kAAz/18ARf/U/1v/zv9l/7v/jf/z/6D/+P9//wkAcf8SAIH/bv+N/y7/nv+6/57/GQCm/zoAof8lAJz/+P+b/8n/p//D/83/t//e/wAAxv8SALL/0P/Z/wUA2f84AM3/WgDQ/3AA5P+nAAQAeAAGAEsABQBIAAoAYwD//64A5P/RANj/pgDr/5wA9P94AA=="),
        (90, "UklGRiQCAABXQVZFZm10IBAAAAABAAIARKwAABCxAgAEABAAZGF0YQACAAD+/1ICAAD+/P3/zwP//2r7///aM///7Sf//5+S//+Q+wAACTj//yD8AABeDQAAz1T//6orAQABxgAAPgoAAEsoAADMBf3/6PEAAEny/v9Z6wMAzvoAAKQB/f+K7gcA1/APACryAQDb/AIA1/gQAMH75f+EA///5f6nAH3/oQJR/FEBzvozAUb2oQTs+7EBPflEAuH5RgSr+soBIfiuAk/7ggPD+2QGp/2WDxj9ohPc/mYKP/wWA0P8TgPQ/CIB7/wA/QX/NfzX/7f7Rv5I+mf+9fpm/3j7QwAb/BEAePyd/o78hv1s/ZL9iv2e/cb9zv0a/jT/Kv68/tn94/70/T7+FP4r/5r93f+5/dP/gf1LALD9RwC0/Zr/iP1I//v9L//3/Rr/Fv7S/wb+YgAr/rf/SP42/x3+sf8j/gQA+P0IABn+CQAH/kIAO/7A/4D+yv+P/qr/zf6y/7H+NQDM/mwA0f4pANz+wv/P/jj/5v6C/zP//v82/4IAQ//BADv/VABa/4j/dP/u/lf/o/8o/00AJf9+AEX/8f9J/8j/Uf+C/1L/i/9J/wwAZ/9IAGH/SABM/9b/Y/+O/37/hv+g/wMAlf+hAH7/yABu/48Acv81AIr/MgCD/68Aiv/SAHr/wAB9/4MAjv9cAIz/SwCY/3gAif+7AKz/qQDZ/3MA+/9bAA=="),
        (150, "UklGRiQCAABXQVZFZm10IBAAAAABAAIARKwAABCxAgAEABAAZGF0YQACAAAAAOj///8WAP7/5v8AAAIA//8KAAAAyf8AAFIA/f9y/wAAkwAAAAQE/f+gIQUAgfj3/2LcDgCPGuj/1gcbAEHs1/9CFTcAFzG+/wIIZQD4CDsAiibhCVIEfgvA8+b08QB8+ir6wAaX8XD/EvnK/pDyuRE089kb5/xfB6X3JwFS/AUJFf4PA7L/y/59AB//Mvqq+a/7j/mE+2z9Nvli+wX4U/zi+pb98fnD/RX+cv9K/Xn+LPtU/9L9xv+C/VH+8f2R/RH9yf2s/Tn99v20/RT/8v6U/oz/Wv5oAIf/BAAq/+L/bP6h/4L+Ef+Z/rH+x/4K/vX+1/0c/yX9zf4p/Vz/Rv3a/iv9Hv+M/Xr/lv14/8L9qP+G/V7/1P2s/5f+Yf/2/p3/pP58/6X+LP/R/tD+x/4E/xT/6v4i/8D+R/85/yL/Of8c/7f+If/2/g3/Xf85/2L/O/9L/w7/qP8B/8z/C//F//L+6f8N/4v/Kv+V/xj/+v8T/1EAH/9OAEr/NwBa/9X/R//O/1j/vP9M/6r/R/+c/0z/ff80/4f/Rv+2/1H/7f9B/83/N/+2/yj/p/89/53/cP+M/7j/hv/3/7L/DwDf/+n/wv+q/7n/jP++/5H/3v+q/wMAtv9EAK//YACs/2sAuv9/AL7/iwDY/40A7f9xAOj/aADp/1gA4f9WAA=="),
    ]
}
