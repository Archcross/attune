#!/usr/bin/env python3
# -*- coding: utf-8 -*-
import sys
import math

__author__ = "Mengjuei Hsieh and The McBopomofo Authors"
__copyright__ = "Copyright 2012 and onwards The McBopomofo Authors"
__license__ = "MIT"

# colloquial.occ 收錄口語語料的詞頻，以此比例與 phrase.occ 的詞頻混合。
COLLOQUIAL_WEIGHT = 0.3


def load_colloquial_occurrences(path="colloquial.occ"):
    occurrences = {}
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if not line.strip() or line[0] == "#":
                continue
            phrase, count = line.split()
            occurrences[phrase] = int(count)
    return occurrences


def main():
    if len(sys.argv) > 1:
        sys.exit('This command does not take any argument')

    norm = 0.0
    fscale = 2.7
    phrases = {}
    exclusion = {}

    try:
        handle = open('phrase.occ', "r")
    except IOError as e:
        print("({})".format(e))
    while True:
        line = handle.readline()
        if not line: break
        if line[0] == '#': continue
        elements = line.rstrip().split()
        phrases[elements[0]] = int(elements[1])
    handle.close()

    try:
        handle = open('exclusion.txt', "r")
    except IOError as e:
        print("({})".format(e))
    while True:
        line = handle.readline()
        if not line: break
        if line[0] == '#': continue
        elements = line.rstrip().split()
        mykey = elements[0]
        myval = elements[1]
        if myval.count(mykey) < 1: continue
        if mykey in exclusion:
            exclusion[mykey].append(myval)
        else:
            exclusion[mykey] = []
            exclusion[mykey].append(myval)
    handle.close()

    for k in exclusion:
        for v in exclusion[k]:
            if k in phrases and v in phrases:
                phrases[k] = phrases[k] - phrases[v]

    for k in phrases:
        norm += fscale ** (len(k) - 1) * phrases[k]

    colloquial = load_colloquial_occurrences()
    colloquial_norm = sum(fscale ** (len(k) - 1) * n for k, n in colloquial.items())

    try:
        handle = open('PhraseFreq.txt', "w")
    except IOError as e:
        print("({})".format(e))
    for k in phrases:
        scale = fscale ** (len(k) - 1)
        written = scale * max(phrases[k], 0.5) / norm
        spoken = scale * colloquial.get(k, 0) / colloquial_norm
        probability = (1 - COLLOQUIAL_WEIGHT) * written + COLLOQUIAL_WEIGHT * spoken
        handle.write('%s %.8f\n' % (k, math.log(probability, 10)))
    handle.close()


if __name__ == '__main__':
    main()
