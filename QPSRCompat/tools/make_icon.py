#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 QPSR 跳转兼容的偏好面板图标（纯标准库，无第三方依赖）。

图标语义：两个首尾相接的水平箭头组成 ⇄ 循环，代表「跳转 / 切换」。
蓝色圆角背景 + 白色双箭头，风格贴近 iOS 设置内的 tweak 图标。
输出 icon.png / icon@2x.png / icon@3x.png 到目标 bundle 目录。
"""
import os
import sys
import zlib
import struct


def lerp(a, b, t):
    return a + (b - a) * t


def clamp(v, lo=0.0, hi=1.0):
    return max(lo, min(hi, v))


def rounded_rect(x, y, w, h, r):
    """判断点 (x, y) 是否在圆角矩形内（像素中心）。"""
    if x < r:
        if y < r:
            return (x - r) ** 2 + (y - r) ** 2 <= r * r
        if y > h - r:
            return (x - r) ** 2 + (y - (h - r)) ** 2 <= r * r
    elif x > w - r:
        if y < r:
            return (x - (w - r)) ** 2 + (y - r) ** 2 <= r * r
        if y > h - r:
            return (x - (w - r)) ** 2 + (y - (h - r)) ** 2 <= r * r
    return 0 <= x <= w and 0 <= y <= h


def point_in_poly(x, y, pts):
    """射线法判断点是否在多边形内。"""
    inside = False
    n = len(pts)
    j = n - 1
    for i in range(n):
        xi, yi = pts[i]
        xj, yj = pts[j]
        if ((yi > y) != (yj > y)) and (x < (xj - xi) * (y - yi) / float(yj - yi) + xi):
            inside = not inside
        j = i
    return inside


def build(size, supersample=3):
    """按逻辑 29pt 等比缩放绘制，返回 RGBA 像素行 list。"""
    scale = size / 29.0
    s = supersample
    # 逻辑坐标下的形状（29x29 画布）
    radius = 6.5
    # 上箭头（向右）+ 下箭头（向左），形成一个循环 ⇄
    shaft_half = 2.0      # 箭杆半高
    head_half = 4.2       # 箭头头部半高
    head_len = 4.0        # 箭头头部长度
    # 上箭头：从 x=6 到 x=23，y=11.2，向右
    up_y = 11.2
    up_x0, up_x1 = 6.0, 23.0
    up_shaft = [(up_x0, up_y - shaft_half), (up_x1 - head_len, up_y - shaft_half),
                (up_x1 - head_len, up_y + shaft_half), (up_x0, up_y + shaft_half)]
    up_head = [(up_x1 - head_len, up_y - head_half), (up_x1, up_y),
               (up_x1 - head_len, up_y + head_half)]
    # 下箭头：从 x=23 到 x=6，y=18.2，向左
    dn_y = 18.2
    dn_x0, dn_x1 = 23.0, 6.0
    dn_shaft = [(dn_x0, dn_y - shaft_half), (dn_x1 + head_len, dn_y - shaft_half),
                (dn_x1 + head_len, dn_y + shaft_half), (dn_x0, dn_y + shaft_half)]
    dn_head = [(dn_x1 + head_len, dn_y - head_half), (dn_x1, dn_y),
               (dn_x1 + head_len, dn_y + head_half)]

    rows = []
    for py in range(size):
        row = []
        for px in range(size):
            acc_bg = [0.0, 0.0, 0.0, 0.0]
            acc_arrow = 0.0
            cnt = 0
            for sy in range(s):
                for sx in range(s):
                    # 像素中心 + 子采样偏移，转逻辑坐标
                    lx = (px + (sx + 0.5) / s) / scale
                    ly = (py + (sy + 0.5) / s) / scale
                    cnt += 1
                    if not rounded_rect(lx, ly, 29.0, 29.0, radius):
                        continue
                    # 背景蓝色渐变（上浅下深）
                    t = clamp(ly / 29.0)
                    r = lerp(0x3F, 0x00, t)
                    g = lerp(0xA8, 0x6E, t)
                    b = lerp(0xFF, 0xD8, t)
                    acc_bg[0] += r
                    acc_bg[1] += g
                    acc_bg[2] += b
                    acc_bg[3] += 255.0
                    if (point_in_poly(lx, ly, up_shaft) or point_in_poly(lx, ly, up_head)
                            or point_in_poly(lx, ly, dn_shaft) or point_in_poly(lx, ly, dn_head)):
                        acc_arrow += 1.0
            if cnt == 0 or acc_bg[3] == 0:
                row.append((0, 0, 0, 0))
                continue
            a = acc_bg[3] / cnt
            ar = acc_bg[0] / (acc_bg[3] / cnt) if acc_bg[3] else 0
            ag = acc_bg[1] / (acc_bg[3] / cnt) if acc_bg[3] else 0
            ab = acc_bg[2] / (acc_bg[3] / cnt) if acc_bg[3] else 0
            cov = acc_arrow / cnt  # 箭头覆盖度（抗锯齿）
            rr = lerp(ar, 255.0, cov)
            gg = lerp(ag, 255.0, cov)
            bb = lerp(ab, 255.0, cov)
            row.append((int(round(rr)), int(round(gg)), int(round(bb)), int(round(a))))
        rows.append(row)
    return rows


def write_png(path, rows):
    h = len(rows)
    w = len(rows[0])
    raw = bytearray()
    for row in rows:
        raw.append(0)  # filter type 0
        for (r, g, b, a) in row:
            raw.extend((r & 0xFF, g & 0xFF, b & 0xFF, a & 0xFF))

    def chunk(tag, data):
        return (struct.pack('>I', len(data)) + tag + data
                + struct.pack('>I', zlib.crc32(tag + data) & 0xFFFFFFFF))

    ihdr = struct.pack('>IIBBBBB', w, h, 8, 6, 0, 0, 0)  # 8bit RGBA
    png = (b'\x89PNG\r\n\x1a\n'
           + chunk(b'IHDR', ihdr)
           + chunk(b'IDAT', zlib.compress(bytes(raw), 9))
           + chunk(b'IEND', b''))
    with open(path, 'wb') as f:
        f.write(png)
    print('wrote %s (%dx%d, %d bytes)' % (path, w, h, len(png)))


def main():
    if len(sys.argv) > 1:
        outdir = sys.argv[1]
    else:
        # 默认输出到偏好面板子工程的 Resources 目录
        outdir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                              'QPSRCompatPrefs', 'Resources')
    os.makedirs(outdir, exist_ok=True)
    for name, size in (('icon.png', 29), ('icon@2x.png', 58), ('icon@3x.png', 87)):
        write_png(os.path.join(outdir, name), build(size))


if __name__ == '__main__':
    main()
