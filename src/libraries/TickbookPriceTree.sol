// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title TickbookPriceTree
/// @notice AVL tree index for active order-book price levels.
/// @dev Keys are unique non-zero prices. Rotations keep best-price lookup logarithmic.
library TickbookPriceTree {
    struct Node {
        uint128 key;
        uint64 left;
        uint64 right;
        uint8 height;
    }

    struct Tree {
        uint64 root;
        uint64 nextNodeId;
        mapping(uint64 nodeId => Node node) nodes;
        mapping(uint128 key => uint64 nodeId) index;
    }

    error InvalidPriceKey();
    error DuplicatePriceKey();
    error MissingPriceKey();

    function insert(Tree storage self, uint128 key) internal {
        if (key == 0) revert InvalidPriceKey();
        if (self.index[key] != 0) revert DuplicatePriceKey();
        self.root = _insert(self, self.root, key);
    }

    function remove(Tree storage self, uint128 key) internal {
        uint64 targetId = self.index[key];
        if (targetId == 0) revert MissingPriceKey();

        Node storage target = self.nodes[targetId];
        uint128 successorKey = 0;
        if (target.left != 0 && target.right != 0) {
            successorKey = _minimumKey(self, target.right);
        }

        self.root = _remove(self, self.root, key);
        delete self.index[key];

        // A two-child deletion copies the successor key into the target node.
        // Keep the key-to-node index pointing at that surviving target node.
        if (successorKey != 0) {
            self.index[successorKey] = targetId;
        }
    }

    function first(Tree storage self) internal view returns (uint128) {
        if (self.root == 0) return 0;
        return _minimumKey(self, self.root);
    }

    function last(Tree storage self) internal view returns (uint128) {
        if (self.root == 0) return 0;

        uint64 cursor = self.root;
        while (self.nodes[cursor].right != 0) {
            cursor = self.nodes[cursor].right;
        }
        return self.nodes[cursor].key;
    }


    function nextHigher(Tree storage self, uint128 key)
        internal
        view
        returns (uint128 candidate)
    {
        uint64 cursor = self.root;
        while (cursor != 0) {
            Node storage node = self.nodes[cursor];
            if (node.key > key) {
                candidate = node.key;
                cursor = node.left;
            } else {
                cursor = node.right;
            }
        }
    }

    function nextLower(Tree storage self, uint128 key)
        internal
        view
        returns (uint128 candidate)
    {
        uint64 cursor = self.root;
        while (cursor != 0) {
            Node storage node = self.nodes[cursor];
            if (node.key < key) {
                candidate = node.key;
                cursor = node.right;
            } else {
                cursor = node.left;
            }
        }
    }

    function contains(Tree storage self, uint128 key) internal view returns (bool) {
        return self.index[key] != 0;
    }

    function _insert(Tree storage self, uint64 root, uint128 key)
        private
        returns (uint64)
    {
        if (root == 0) {
            uint64 nodeId = ++self.nextNodeId;
            self.nodes[nodeId] = Node({key: key, left: 0, right: 0, height: 1});
            self.index[key] = nodeId;
            return nodeId;
        }

        Node storage node = self.nodes[root];
        if (key < node.key) {
            node.left = _insert(self, node.left, key);
        } else if (key > node.key) {
            node.right = _insert(self, node.right, key);
        } else {
            revert DuplicatePriceKey();
        }

        _updateHeight(self, root);
        return _rebalance(self, root);
    }

    function _remove(Tree storage self, uint64 root, uint128 key)
        private
        returns (uint64)
    {
        if (root == 0) return 0;

        Node storage node = self.nodes[root];
        if (key < node.key) {
            node.left = _remove(self, node.left, key);
        } else if (key > node.key) {
            node.right = _remove(self, node.right, key);
        } else {
            if (node.left == 0) return node.right;
            if (node.right == 0) return node.left;

            uint128 successorKey = _minimumKey(self, node.right);
            node.key = successorKey;
            node.right = _remove(self, node.right, successorKey);
        }

        _updateHeight(self, root);
        return _rebalance(self, root);
    }

    function _minimumKey(Tree storage self, uint64 root)
        private
        view
        returns (uint128)
    {
        uint64 cursor = root;
        while (self.nodes[cursor].left != 0) {
            cursor = self.nodes[cursor].left;
        }
        return self.nodes[cursor].key;
    }

    function _height(Tree storage self, uint64 nodeId)
        private
        view
        returns (uint8)
    {
        return nodeId == 0 ? 0 : self.nodes[nodeId].height;
    }

    function _balanceFactor(Tree storage self, uint64 nodeId)
        private
        view
        returns (int256)
    {
        Node storage node = self.nodes[nodeId];
        return int256(uint256(_height(self, node.left)))
            - int256(uint256(_height(self, node.right)));
    }

    function _updateHeight(Tree storage self, uint64 nodeId) private {
        Node storage node = self.nodes[nodeId];
        uint8 leftHeight = _height(self, node.left);
        uint8 rightHeight = _height(self, node.right);
        node.height = (leftHeight > rightHeight ? leftHeight : rightHeight) + 1;
    }

    function _rebalance(Tree storage self, uint64 root)
        private
        returns (uint64)
    {
        int256 balance = _balanceFactor(self, root);

        if (balance > 1) {
            uint64 left = self.nodes[root].left;
            if (_balanceFactor(self, left) < 0) {
                self.nodes[root].left = _rotateLeft(self, left);
            }
            return _rotateRight(self, root);
        }

        if (balance < -1) {
            uint64 right = self.nodes[root].right;
            if (_balanceFactor(self, right) > 0) {
                self.nodes[root].right = _rotateRight(self, right);
            }
            return _rotateLeft(self, root);
        }

        return root;
    }

    function _rotateLeft(Tree storage self, uint64 pivot)
        private
        returns (uint64 newRoot)
    {
        uint64 newRootId = self.nodes[pivot].right;
        uint64 transferred = self.nodes[newRootId].left;

        self.nodes[newRootId].left = pivot;
        self.nodes[pivot].right = transferred;

        _updateHeight(self, pivot);
        _updateHeight(self, newRootId);
        return newRootId;
    }

    function _rotateRight(Tree storage self, uint64 pivot)
        private
        returns (uint64 newRoot)
    {
        uint64 newRootId = self.nodes[pivot].left;
        uint64 transferred = self.nodes[newRootId].right;

        self.nodes[newRootId].right = pivot;
        self.nodes[pivot].left = transferred;

        _updateHeight(self, pivot);
        _updateHeight(self, newRootId);
        return newRootId;
    }
}
