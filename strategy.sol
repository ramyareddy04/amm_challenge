// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AMMStrategyBase} from "./AMMStrategyBase.sol";
import {TradeInfo} from "./IAMMStrategy.sol";

/// @title AdaptiveEdge
/// @notice Adaptive fee strategy for the original Paradigm AMM Challenge.
/// @dev Combines SigmaAdaptive state estimation with yq fee optimization.
contract Strategy is AMMStrategyBase {
    // Storage slots
    // 0 bidFee, 1 askFee, 2 lastTimestamp
    // 3 dirState, 4 actEma, 5 pHat, 6 sigmaHat
    // 7 lambdaHat, 8 sizeHat, 9 toxEma, 10 stepTradeCount

    uint256 constant FEE_FLOOR = 3 * BPS;

    uint256 constant ELAPSED_CAP = 8;
    uint256 constant STEP_COUNT_CAP = 64;

    // Fair price estimation
    uint256 constant PHAT_ALPHA = 26e16;
    uint256 constant PHAT_ALPHA_RETAIL = 5e16;
    // V2: weight for a first-in-step trade that is small (arb-like).
    // Arbs stop at the no-arb boundary, so their implied price is a
    // clean read on fair value. Set equal to PHAT_ALPHA to disable.
    uint256 constant PHAT_ALPHA_ARB = 30e16;
    // V2: 1 = scale pHat gain by elapsed steps: 1-(1-alpha)^elapsed.
    // 0 = fixed gain (original behavior).
    uint256 constant GAP_AWARE_GAIN = 0;
    uint256 constant GATE_SIGMA_MULT = 10;
    uint256 constant MIN_GATE = 3e16;

    // Volatility
    uint256 constant SIGMA_DECAY = 824e15;
    uint256 constant RET_CAP = WAD / 10;

    // State decay
    uint256 constant DIR_DECAY = 8e17;
    uint256 constant ACT_DECAY = 7e17;
    uint256 constant SIZE_DECAY = 7e17;
    uint256 constant TOX_DECAY = 91e16;
    uint256 constant LAMBDA_DECAY = 99e16;

    // Signal updates
    uint256 constant SIGNAL_THRESHOLD = WAD / 500;
    uint256 constant DIR_IMPACT_MULT = 2;
    uint256 constant DIR_PUSH_CAP = WAD / 4;

    uint256 constant ACT_ALPHA = 15e15;
    uint256 constant SIZE_ALPHA = 182e15;
    uint256 constant TOX_ALPHA = 949e15;

    uint256 constant TOX_CAP = WAD / 5;
    uint256 constant TRADE_RATIO_CAP = WAD / 5;
    uint256 constant LAMBDA_CAP = 5 * WAD;

    // Fee model
    uint256 constant SIGMA_COEF = 2e17;
    uint256 constant LAMBDA_COEF = 12 * BPS;
    uint256 constant FLOW_SIZE_COEF = 4842 * BPS;

    // Toxicity
    uint256 constant TOX_LINEAR_COEF = 250 * BPS;
    uint256 constant TOX_QUAD_COEF = 11700 * BPS;
    uint256 constant TOX_CUBIC_COEF = 15000 * BPS;
    uint256 constant ACTIVITY_COEF = 91843 * BPS;
    uint256 constant SIGMA_TOX_COEF = 500 * BPS;

    // Directional skew
    uint256 constant DIR_COEF = 20 * BPS;
    uint256 constant DIR_TOX_COEF = 100 * BPS;

    // Stale price protection
    uint256 constant STALE_DIR_COEF = 6850 * BPS;
    uint256 constant STALE_ATTRACT_FRAC = 1124e15;

    // Trade-aligned protection
    uint256 constant TRADE_TOX_BOOST = 2500 * BPS;

    // Tail compression
    uint256 constant TAIL_KNEE = 500 * BPS;
    uint256 constant TAIL_SLOPE_PROTECT = 93e16;
    uint256 constant TAIL_SLOPE_ATTRACT = 955e15;

    function afterInitialize(
        uint256 initialX,
        uint256 initialY
    ) external override returns (uint256, uint256) {
        require(initialX > 0 && initialY > 0, "Invalid reserves");

        slots[0] = FEE_FLOOR;
        slots[1] = FEE_FLOOR;
        slots[2] = 0;

        // Neutral directional pressure
        slots[3] = WAD;

        // Activity
        slots[4] = 0;

        // Initial fair price
        slots[5] = wdiv(initialY, initialX);

        // Initial volatility estimate: 0.095%
        slots[6] = 95e13;

        // Initial arrival rate: 0.8 trades/step
        slots[7] = 8e17;

        // Initial trade size estimate: 0.2%
        slots[8] = WAD / 500;

        slots[9] = 0;
        slots[10] = 0;

        return (FEE_FLOOR, FEE_FLOOR);
    }

    function afterSwap(TradeInfo calldata trade)
        external
        override
        returns (uint256 bidFee, uint256 askFee)
    {
        uint256 prevBidFee = slots[0];
        uint256 prevAskFee = slots[1];
        uint256 lastTs = slots[2];

        uint256 dirState = slots[3];
        uint256 actEma = slots[4];
        uint256 pHat = slots[5];
        uint256 sigmaHat = slots[6];
        uint256 lambdaHat = slots[7];
        uint256 sizeHat = slots[8];
        uint256 toxEma = slots[9];
        uint256 stepTradeCount = slots[10];

        if (trade.reserveX == 0 || trade.reserveY == 0) {
            return (prevBidFee, prevAskFee);
        }

        // 1. Timestep transition and state decay
        bool newStep = trade.timestamp > lastTs;
        uint256 elapsed = 1;

        if (newStep) {
            uint256 elapsedRaw = trade.timestamp - lastTs;
            elapsed = elapsedRaw > ELAPSED_CAP
                ? ELAPSED_CAP
                : elapsedRaw;

            dirState = _decayCentered(
                dirState, DIR_DECAY, elapsed
            );

            actEma = wmul(
                actEma, _powWad(ACT_DECAY, elapsed)
            );

            sizeHat = wmul(
                sizeHat, _powWad(SIZE_DECAY, elapsed)
            );

            toxEma = wmul(
                toxEma, _powWad(TOX_DECAY, elapsed)
            );

            if (stepTradeCount > 0 && elapsedRaw > 0) {
                uint256 observed = stepTradeCount * WAD
                    / elapsedRaw;

                if (observed > LAMBDA_CAP) {
                    observed = LAMBDA_CAP;
                }

                lambdaHat = wmul(lambdaHat, LAMBDA_DECAY)
                    + wmul(observed, WAD - LAMBDA_DECAY);
            }

            stepTradeCount = 0;
        }

        bool firstInStep = stepTradeCount == 0;

        // 2. Spot and fee-adjusted implied price
        uint256 spot = wdiv(
            trade.reserveY, trade.reserveX
        );

        if (pHat == 0) pHat = spot;

        uint256 feeUsed = trade.isBuy
            ? prevBidFee
            : prevAskFee;

        uint256 gamma = feeUsed < WAD
            ? WAD - feeUsed
            : 1;

        uint256 impliedPrice = trade.isBuy
            ? wmul(spot, gamma)
            : wdiv(spot, gamma);

        uint256 ret = wdiv(
            absDiff(impliedPrice, pHat), pHat
        );

        // 3. Adaptive fair-price filter
        uint256 gate = sigmaHat * GATE_SIGMA_MULT;

        if (gate < MIN_GATE) gate = MIN_GATE;

        uint256 tradeRatio = wdiv(
            trade.amountY, trade.reserveY
        );

        if (tradeRatio > TRADE_RATIO_CAP) {
            tradeRatio = TRADE_RATIO_CAP;
        }

        uint256 alpha;

        if (firstInStep) {
            alpha = tradeRatio <= SIGNAL_THRESHOLD
                ? PHAT_ALPHA_ARB
                : PHAT_ALPHA;
        } else {
            alpha = PHAT_ALPHA_RETAIL;
        }

        if (GAP_AWARE_GAIN == 1 && elapsed > 1) {
            alpha = WAD - _powWad(WAD - alpha, elapsed);
        }

        if (ret <= gate) {
            pHat = wmul(pHat, WAD - alpha)
                + wmul(impliedPrice, alpha);
        }

        // Update volatility once per timestep.
        // Rejected observations still contribute to volatility.
        if (firstInStep) {
            uint256 cappedRet = ret > RET_CAP
                ? RET_CAP
                : ret;

            // V2: a move over `elapsed` steps scales with sqrt(elapsed),
            // so normalize to a per-step observation.
            if (elapsed > 1) {
                cappedRet = wdiv(
                    cappedRet, _isqrt(elapsed * WAD) * 1e9
                );
            }

            sigmaHat = wmul(sigmaHat, SIGMA_DECAY)
                + wmul(cappedRet, WAD - SIGMA_DECAY);
        }

        // 4. Directional pressure (tradeRatio computed above)
        if (tradeRatio > SIGNAL_THRESHOLD) {
            uint256 push = tradeRatio * DIR_IMPACT_MULT;

            if (push > DIR_PUSH_CAP) {
                push = DIR_PUSH_CAP;
            }

            // isBuy means AMM bought X.
            if (trade.isBuy) {
                dirState += push;

                if (dirState > 2 * WAD) {
                    dirState = 2 * WAD;
                }
            } else {
                dirState = dirState > push
                    ? dirState - push
                    : 0;
            }

            actEma = wmul(actEma, WAD - ACT_ALPHA)
                + wmul(tradeRatio, ACT_ALPHA);

            sizeHat = wmul(sizeHat, WAD - SIZE_ALPHA)
                + wmul(tradeRatio, SIZE_ALPHA);

            if (sizeHat > WAD) sizeHat = WAD;
        }

        // 5. Toxicity
        uint256 toxicity = wdiv(
            absDiff(spot, pHat), pHat
        );

        if (toxicity > TOX_CAP) {
            toxicity = TOX_CAP;
        }

        toxEma = wmul(toxEma, WAD - TOX_ALPHA)
            + wmul(toxicity, TOX_ALPHA);

        // 6. Count trades in the current timestep
        if (stepTradeCount < STEP_COUNT_CAP) {
            stepTradeCount++;
        }

        // 7. Common fee
        uint256 flowSize = wmul(lambdaHat, sizeHat);

        uint256 baseFee = FEE_FLOOR
            + wmul(SIGMA_COEF, sigmaHat)
            + wmul(LAMBDA_COEF, lambdaHat)
            + wmul(FLOW_SIZE_COEF, flowSize);

        uint256 tox2 = wmul(toxEma, toxEma);
        uint256 tox3 = wmul(tox2, toxEma);

        uint256 toxicityFee =
            wmul(TOX_LINEAR_COEF, toxEma)
            + wmul(TOX_QUAD_COEF, tox2)
            + wmul(TOX_CUBIC_COEF, tox3);

        uint256 interaction = wmul(
            SIGMA_TOX_COEF,
            wmul(sigmaHat, toxEma)
        );

        uint256 midFee = baseFee
            + toxicityFee
            + wmul(ACTIVITY_COEF, actEma)
            + interaction;

        // 8. Directional fee skew
        uint256 dirDev = absDiff(dirState, WAD);

        // AMM buying X indicates buy pressure.
        // Protect ask, attract bid.
        bool buyPressure = dirState >= WAD;

        uint256 skew = wmul(DIR_COEF, dirDev)
            + wmul(
                DIR_TOX_COEF,
                wmul(dirDev, toxEma)
            );

        if (buyPressure) {
            askFee = midFee + skew;
            bidFee = midFee > skew
                ? midFee - skew
                : FEE_FLOOR;
        } else {
            bidFee = midFee + skew;
            askFee = midFee > skew
                ? midFee - skew
                : FEE_FLOOR;
        }

        // 9. Stale-price directional protection
        uint256 staleShift = wmul(
            STALE_DIR_COEF, toxEma
        );

        uint256 attractShift = wmul(
            staleShift, STALE_ATTRACT_FRAC
        );

        if (spot >= pHat) {
            bidFee += staleShift;

            askFee = askFee > attractShift
                ? askFee - attractShift
                : FEE_FLOOR;
        } else {
            askFee += staleShift;

            bidFee = bidFee > attractShift
                ? bidFee - attractShift
                : FEE_FLOOR;
        }

        // 10. Trade-aligned adverse-selection protection
        bool aligned =
            (trade.isBuy && spot >= pHat)
            || (!trade.isBuy && spot < pHat);

        if (aligned) {
            uint256 boost = wmul(
                TRADE_TOX_BOOST, tradeRatio
            );

            if (trade.isBuy) {
                bidFee += boost;
            } else {
                askFee += boost;
            }
        }

        // 11. Asymmetric tail compression
        if (buyPressure) {
            askFee = _compress(
                askFee, TAIL_SLOPE_PROTECT
            );

            bidFee = _compress(
                bidFee, TAIL_SLOPE_ATTRACT
            );
        } else {
            bidFee = _compress(
                bidFee, TAIL_SLOPE_PROTECT
            );

            askFee = _compress(
                askFee, TAIL_SLOPE_ATTRACT
            );
        }

        bidFee = clampFee(bidFee);
        askFee = clampFee(askFee);

        // 12. Persist state
        slots[0] = bidFee;
        slots[1] = askFee;
        slots[2] = trade.timestamp;
        slots[3] = dirState;
        slots[4] = actEma;
        slots[5] = pHat;
        slots[6] = sigmaHat;
        slots[7] = lambdaHat;
        slots[8] = sizeHat;
        slots[9] = toxEma;
        slots[10] = stepTradeCount;

        return (bidFee, askFee);
    }

    function _compress(
        uint256 fee,
        uint256 slope
    ) internal pure returns (uint256) {
        if (fee <= TAIL_KNEE) return fee;

        return TAIL_KNEE
            + wmul(fee - TAIL_KNEE, slope);
    }

    function _isqrt(uint256 x) internal pure returns (uint256 z) {
        if (x == 0) return 0;

        z = x;
        uint256 y = (x + 1) / 2;

        while (y < z) {
            z = y;
            y = (x / y + y) / 2;
        }
    }

    function _powWad(
        uint256 factor,
        uint256 exponent
    ) internal pure returns (uint256 result) {
        result = WAD;

        while (exponent > 0) {
            if ((exponent & 1) != 0) {
                result = wmul(result, factor);
            }

            factor = wmul(factor, factor);
            exponent >>= 1;
        }
    }

    function _decayCentered(
        uint256 value,
        uint256 decay,
        uint256 elapsed
    ) internal pure returns (uint256) {
        uint256 factor = _powWad(decay, elapsed);

        if (value >= WAD) {
            return WAD + wmul(value - WAD, factor);
        }

        return WAD - wmul(WAD - value, factor);
    }

    function getName()
        external
        pure
        override
        returns (string memory)
    {
        return "AdaptiveEdgeV2";
    }
}
